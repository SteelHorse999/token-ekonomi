-- ============================================================
-- Migration: 009C.2 - Group Achievement Evaluator
-- Target: Sandbox only
-- Wallet reward posting is intentionally deferred to 009C.3.
-- ============================================================

BEGIN;

CREATE TABLE public.habit_group_evaluation_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    root_group_id uuid NOT NULL,
    trigger_checkin_id uuid NOT NULL,
    habit_program_id uuid NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    completed_at timestamptz,
    details jsonb NOT NULL DEFAULT '{}'::jsonb,

    CONSTRAINT habit_group_evaluation_runs_once
        UNIQUE (root_group_id, trigger_checkin_id, habit_program_id),

    CONSTRAINT hger_root_program_fk
        FOREIGN KEY (root_group_id, habit_program_id)
        REFERENCES public.habit_rule_groups(id, habit_program_id)
        ON DELETE RESTRICT,

    CONSTRAINT hger_checkin_fk
        FOREIGN KEY (trigger_checkin_id)
        REFERENCES public.habit_checkins(id)
        ON DELETE RESTRICT,

    CONSTRAINT hger_program_fk
        FOREIGN KEY (habit_program_id)
        REFERENCES public.habit_programs(id)
        ON DELETE RESTRICT
);

CREATE INDEX idx_hger_trigger_checkin
    ON public.habit_group_evaluation_runs(trigger_checkin_id);

ALTER TABLE public.habit_group_evaluation_runs ENABLE ROW LEVEL SECURITY;

-- Registry is internal-only. Client access will be mediated by approved RPCs.
REVOKE ALL ON TABLE public.habit_group_evaluation_runs
    FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.evaluate_habit_rule_groups(
    p_habit_program_id uuid,
    p_trigger_checkin_id uuid
)
RETURNS TABLE (
    result_root_group_id uuid,
    result_evaluated_node_id uuid,
    result_evaluation_no bigint,
    result_outcome text,
    result_achievements_consumed integer,
    result_run_id uuid
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
    v_checkin public.habit_checkins%ROWTYPE;
    v_habit_program public.habit_programs%ROWTYPE;
    v_habit public.habits%ROWTYPE;
    v_program public.programs%ROWTYPE;
    v_root public.habit_rule_groups%ROWTYPE;
    v_group record;
    v_child record;
    v_candidate uuid;
    v_run_id uuid;
    v_evaluation_id uuid;
    v_evaluation_no bigint;
    v_selected_ids uuid[];
    v_ready boolean;
    v_root_completed boolean;
    v_consumed integer;
    v_unit_no integer;
    v_processed_count integer;
    v_max_units_per_root integer := 1000;
BEGIN
    -- Lock check-in and its habit-program link. This serializes evaluator
    -- calls with the existing check-in processing path.
    SELECT *
      INTO v_checkin
      FROM public.habit_checkins
     WHERE id = p_trigger_checkin_id
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Trigger check-in not found';
    END IF;

    IF v_checkin.habit_program_id <> p_habit_program_id THEN
        RAISE EXCEPTION 'Trigger check-in does not belong to supplied habit-program';
    END IF;

    IF v_checkin.status <> 'completed' THEN
        RAISE EXCEPTION 'Only completed check-ins can trigger group evaluation';
    END IF;

    SELECT *
      INTO v_habit_program
      FROM public.habit_programs
     WHERE id = p_habit_program_id
     FOR UPDATE;

    IF NOT FOUND OR v_habit_program.status <> 'active' THEN
        RAISE EXCEPTION 'Habit-program link does not exist or is not active';
    END IF;

    SELECT *
      INTO v_habit
      FROM public.habits
     WHERE id = v_habit_program.habit_id;

    IF NOT FOUND OR v_habit.status <> 'active' THEN
        RAISE EXCEPTION 'Habit does not exist or is not active';
    END IF;

    SELECT *
      INTO v_program
      FROM public.programs
     WHERE id = v_habit_program.program_id;

    IF NOT FOUND OR v_program.status <> 'active' THEN
        RAISE EXCEPTION 'Program does not exist or is not active';
    END IF;

    -- Deterministic configuration lock order.
    PERFORM 1
      FROM public.habit_rule_groups
     WHERE habit_program_id = p_habit_program_id
     ORDER BY id
     FOR UPDATE;

    FOR v_root IN
        SELECT g.*
          FROM public.habit_rule_groups g
         WHERE g.habit_program_id = p_habit_program_id
           AND g.parent_group_id IS NULL
           AND g.node_type = 'group'
           AND g.is_active = true
         ORDER BY g.priority, g.id
    LOOP
        -- Unique run row is the idempotency gate. It is committed atomically
        -- with evaluations and consumption records.
        v_run_id := NULL;

        INSERT INTO public.habit_group_evaluation_runs (
            root_group_id, trigger_checkin_id, habit_program_id, details
        )
        VALUES (
            v_root.id, p_trigger_checkin_id, p_habit_program_id,
            jsonb_build_object('status', 'processing')
        )
        ON CONFLICT (root_group_id, trigger_checkin_id, habit_program_id)
        DO NOTHING
        RETURNING id INTO v_run_id;

        IF v_run_id IS NULL THEN
            CONTINUE;
        END IF;

        -- One-time root already completed in an earlier run.
        IF v_root.reward_behavior = 'one_time'
           AND EXISTS (
                SELECT 1
                  FROM public.habit_group_evaluations e
                 WHERE e.root_group_id = v_root.id
                   AND e.evaluated_node_id = v_root.id
                   AND e.habit_program_id = p_habit_program_id
                   AND e.outcome = 'completed'
           )
        THEN
            INSERT INTO public.habit_group_evaluations (
                root_group_id, evaluated_node_id, habit_program_id,
                trigger_checkin_id, outcome, details
            )
            VALUES (
                v_root.id, v_root.id, p_habit_program_id,
                p_trigger_checkin_id, 'one_time_closed',
                jsonb_build_object('reason', 'root_already_completed')
            )
            RETURNING id, evaluation_no
                 INTO v_evaluation_id, v_evaluation_no;

            result_root_group_id := v_root.id;
            result_evaluated_node_id := v_root.id;
            result_evaluation_no := v_evaluation_no;
            result_outcome := 'one_time_closed';
            result_achievements_consumed := 0;
            result_run_id := v_run_id;
            RETURN NEXT;

            UPDATE public.habit_group_evaluation_runs
               SET completed_at = now(),
                   details = jsonb_build_object(
                       'status', 'completed',
                       'outcome', 'one_time_closed'
                   )
             WHERE id = v_run_id;
            CONTINUE;
        END IF;

        v_processed_count := 0;
        v_root_completed := false;

        -- Evaluate nested groups deepest-first. Only active descendants
        -- reachable from this active root are included.
        FOR v_group IN
            WITH RECURSIVE tree AS (
                SELECT g.id, g.parent_group_id, 0 AS depth
                  FROM public.habit_rule_groups g
                 WHERE g.id = v_root.id
                   AND g.habit_program_id = p_habit_program_id
                   AND g.is_active = true
                UNION ALL
                SELECT child.id, child.parent_group_id, tree.depth + 1
                  FROM public.habit_rule_groups child
                  JOIN tree ON child.parent_group_id = tree.id
                 WHERE child.habit_program_id = p_habit_program_id
                   AND child.is_active = true
                   AND tree.depth < 32
            )
            SELECT g.*, tree.depth
              FROM tree
              JOIN public.habit_rule_groups g ON g.id = tree.id
             WHERE tree.depth > 0
               AND g.node_type = 'group'
             ORDER BY tree.depth DESC, g.priority, g.id
        LOOP
            -- A nested group can emit multiple units if it has enough
            -- unconsumed child achievements.
            LOOP
                v_selected_ids := ARRAY[]::uuid[];
                v_ready := true;

                IF v_group.operator = 'and' THEN
                    FOR v_child IN
                        SELECT c.id, c.node_type
                          FROM public.habit_rule_groups c
                         WHERE c.parent_group_id = v_group.id
                           AND c.habit_program_id = p_habit_program_id
                           AND c.is_active = true
                         ORDER BY c.priority, c.id
                    LOOP
                        v_candidate := NULL;

                        SELECT a.id
                          INTO v_candidate
                          FROM public.habit_rule_achievements a
                         WHERE a.node_id = v_child.id
                           AND a.habit_program_id = p_habit_program_id
                           AND a.achievement_kind =
                               CASE WHEN v_child.node_type = 'rule' THEN 'rule' ELSE 'group' END
                           AND NOT EXISTS (
                               SELECT 1
                                 FROM public.habit_group_achievement_consumptions x
                                WHERE x.achievement_id = a.id
                           )
                         ORDER BY a.processed_at, a.created_at, a.id
                         LIMIT 1
                         FOR UPDATE OF a;

                        IF v_candidate IS NULL THEN
                            v_ready := false;
                            EXIT;
                        END IF;

                        v_selected_ids := array_append(v_selected_ids, v_candidate);
                    END LOOP;

                    IF cardinality(v_selected_ids) = 0 THEN
                        v_ready := false;
                    END IF;
                ELSE
                    v_candidate := NULL;

                    SELECT a.id
                      INTO v_candidate
                      FROM public.habit_rule_groups c
                      JOIN public.habit_rule_achievements a
                        ON a.node_id = c.id
                       AND a.habit_program_id = c.habit_program_id
                     WHERE c.parent_group_id = v_group.id
                       AND c.habit_program_id = p_habit_program_id
                       AND c.is_active = true
                       AND a.achievement_kind =
                           CASE WHEN c.node_type = 'rule' THEN 'rule' ELSE 'group' END
                       AND NOT EXISTS (
                           SELECT 1
                             FROM public.habit_group_achievement_consumptions x
                            WHERE x.achievement_id = a.id
                       )
                     ORDER BY a.processed_at, a.created_at,
                              c.priority, c.id, a.id
                     LIMIT 1
                     FOR UPDATE OF a;

                    IF v_candidate IS NOT NULL THEN
                        v_selected_ids := ARRAY[v_candidate];
                    ELSE
                        v_ready := false;
                    END IF;
                END IF;

                EXIT WHEN NOT v_ready;

                v_processed_count := v_processed_count + 1;
                IF v_processed_count > v_max_units_per_root THEN
                    RAISE EXCEPTION 'Group evaluation exceeded % completions for root %',
                        v_max_units_per_root, v_root.id;
                END IF;

                INSERT INTO public.habit_group_evaluations (
                    root_group_id, evaluated_node_id, habit_program_id,
                    trigger_checkin_id, outcome, details
                )
                VALUES (
                    v_root.id, v_group.id, p_habit_program_id,
                    p_trigger_checkin_id, 'completed',
                    jsonb_build_object(
                        'operator', v_group.operator,
                        'selected_achievement_ids', to_jsonb(v_selected_ids),
                        'depth', v_group.depth
                    )
                )
                RETURNING id, evaluation_no
                     INTO v_evaluation_id, v_evaluation_no;

                INSERT INTO public.habit_group_achievement_consumptions (
                    evaluation_id, achievement_id, consumed_by_node_id,
                    habit_program_id
                )
                SELECT v_evaluation_id, selected.id, v_group.id, p_habit_program_id
                  FROM unnest(v_selected_ids) AS selected(id);

                GET DIAGNOSTICS v_consumed = ROW_COUNT;

                SELECT COALESCE(MAX(a.unit_no), 0) + 1
                  INTO v_unit_no
                  FROM public.habit_rule_achievements a
                 WHERE a.node_id = v_group.id
                   AND a.source_checkin_id = p_trigger_checkin_id;

                INSERT INTO public.habit_rule_achievements (
                    node_id, habit_program_id, source_checkin_id,
                    achievement_kind, unit_no, activity_date, processed_at
                )
                VALUES (
                    v_group.id, p_habit_program_id, p_trigger_checkin_id,
                    'group', v_unit_no, v_checkin.activity_date, now()
                );

                result_root_group_id := v_root.id;
                result_evaluated_node_id := v_group.id;
                result_evaluation_no := v_evaluation_no;
                result_outcome := 'completed';
                result_achievements_consumed := v_consumed;
                result_run_id := v_run_id;
                RETURN NEXT;
            END LOOP;
        END LOOP;

        -- Root evaluation consumes the available child achievements.
        LOOP
            v_selected_ids := ARRAY[]::uuid[];
            v_ready := true;

            IF v_root.operator = 'and' THEN
                FOR v_child IN
                    SELECT c.id
                      FROM public.habit_rule_groups c
                     WHERE c.parent_group_id = v_root.id
                       AND c.habit_program_id = p_habit_program_id
                       AND c.is_active = true
                     ORDER BY c.priority, c.id
                LOOP
                    v_candidate := NULL;

                    SELECT a.id
                      INTO v_candidate
                      FROM public.habit_rule_achievements a
                     WHERE a.node_id = v_child.id
                       AND a.habit_program_id = p_habit_program_id
                       AND NOT EXISTS (
                           SELECT 1
                             FROM public.habit_group_achievement_consumptions x
                            WHERE x.achievement_id = a.id
                       )
                     ORDER BY a.processed_at, a.created_at, a.id
                     LIMIT 1
                     FOR UPDATE OF a;

                    IF v_candidate IS NULL THEN
                        v_ready := false;
                        EXIT;
                    END IF;

                    v_selected_ids := array_append(v_selected_ids, v_candidate);
                END LOOP;

                IF cardinality(v_selected_ids) = 0 THEN
                    v_ready := false;
                END IF;
            ELSE
                v_candidate := NULL;

                SELECT a.id
                  INTO v_candidate
                  FROM public.habit_rule_groups c
                  JOIN public.habit_rule_achievements a
                    ON a.node_id = c.id
                   AND a.habit_program_id = c.habit_program_id
                 WHERE c.parent_group_id = v_root.id
                   AND c.habit_program_id = p_habit_program_id
                   AND c.is_active = true
                   AND a.achievement_kind =
                       CASE WHEN c.node_type = 'rule' THEN 'rule' ELSE 'group' END
                   AND NOT EXISTS (
                       SELECT 1
                         FROM public.habit_group_achievement_consumptions x
                        WHERE x.achievement_id = a.id
                   )
                 ORDER BY a.processed_at, a.created_at,
                          c.priority, c.id, a.id
                 LIMIT 1
                 FOR UPDATE OF a;

                IF v_candidate IS NOT NULL THEN
                    v_selected_ids := ARRAY[v_candidate];
                ELSE
                    v_ready := false;
                END IF;
            END IF;

            EXIT WHEN NOT v_ready;

            v_processed_count := v_processed_count + 1;
            IF v_processed_count > v_max_units_per_root THEN
                RAISE EXCEPTION 'Group evaluation exceeded % completions for root %',
                    v_max_units_per_root, v_root.id;
            END IF;

            INSERT INTO public.habit_group_evaluations (
                root_group_id, evaluated_node_id, habit_program_id,
                trigger_checkin_id, outcome, details
            )
            VALUES (
                v_root.id, v_root.id, p_habit_program_id,
                p_trigger_checkin_id, 'completed',
                jsonb_build_object(
                    'operator', v_root.operator,
                    'selected_achievement_ids', to_jsonb(v_selected_ids),
                    'depth', 0
                )
            )
            RETURNING id, evaluation_no
                 INTO v_evaluation_id, v_evaluation_no;

            INSERT INTO public.habit_group_achievement_consumptions (
                evaluation_id, achievement_id, consumed_by_node_id,
                habit_program_id
            )
            SELECT v_evaluation_id, selected.id, v_root.id, p_habit_program_id
              FROM unnest(v_selected_ids) AS selected(id);

            GET DIAGNOSTICS v_consumed = ROW_COUNT;
            v_root_completed := true;

            result_root_group_id := v_root.id;
            result_evaluated_node_id := v_root.id;
            result_evaluation_no := v_evaluation_no;
            result_outcome := 'completed';
            result_achievements_consumed := v_consumed;
            result_run_id := v_run_id;
            RETURN NEXT;

            IF v_root.reward_behavior = 'one_time' THEN
                EXIT;
            END IF;
        END LOOP;

        IF NOT v_root_completed THEN
            INSERT INTO public.habit_group_evaluations (
                root_group_id, evaluated_node_id, habit_program_id,
                trigger_checkin_id, outcome, details
            )
            VALUES (
                v_root.id, v_root.id, p_habit_program_id,
                p_trigger_checkin_id, 'not_ready',
                jsonb_build_object('reason', 'no_complete_child_set_available')
            )
            RETURNING id, evaluation_no
                 INTO v_evaluation_id, v_evaluation_no;

            result_root_group_id := v_root.id;
            result_evaluated_node_id := v_root.id;
            result_evaluation_no := v_evaluation_no;
            result_outcome := 'not_ready';
            result_achievements_consumed := 0;
            result_run_id := v_run_id;
            RETURN NEXT;
        END IF;

        UPDATE public.habit_group_evaluation_runs
           SET completed_at = now(),
               details = jsonb_build_object(
                   'status', 'completed',
                   'root_completion_count', (
                       SELECT count(*)
                         FROM public.habit_group_evaluations e
                        WHERE e.root_group_id = v_root.id
                          AND e.evaluated_node_id = v_root.id
                          AND e.trigger_checkin_id = p_trigger_checkin_id
                          AND e.habit_program_id = p_habit_program_id
                          AND e.outcome = 'completed'
                   )
               )
         WHERE id = v_run_id;
    END LOOP;

    RETURN;
END;
$function$;

REVOKE ALL ON FUNCTION public.evaluate_habit_rule_groups(uuid, uuid)
    FROM PUBLIC, anon, authenticated;

COMMIT;
