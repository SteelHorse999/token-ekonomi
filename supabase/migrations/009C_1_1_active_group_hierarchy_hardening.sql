-- ============================================================
-- Migration: 009C.1.1
-- Active Group Hierarchy Hardening
--
-- Purpose:
-- Skip grouped rules when the rule itself or any ancestor
-- group is inactive, or the hierarchy does not reach a
-- valid root group.
--
-- Legacy rules remain unaffected.
-- Existing check-in evaluations remain idempotent.
-- ============================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.process_habit_checkin(
    p_habit_checkin_id uuid,
    p_actor_person_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(
    evaluated_rule_id uuid,
    metric_value numeric,
    threshold_crossings integer,
    tokens_awarded numeric,
    wallet_transaction_id uuid
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$

DECLARE
    v_checkin public.habit_checkins%rowtype;
    v_habit_program public.habit_programs%rowtype;
    v_habit public.habits%rowtype;
    v_program public.programs%rowtype;
    v_rule public.habit_rules%rowtype;
    v_wallet public.wallets%rowtype;
    v_progress public.habit_rule_progress%rowtype;
    v_transaction public.wallet_transactions%rowtype;
    v_existing public.habit_rule_evaluations%rowtype;

    v_metric text;
    v_threshold numeric(14,3);
    v_metric_value numeric(14,3);
    v_progress_before numeric(14,3);
    v_progress_after numeric(14,3);
    v_crossings integer;
    v_crossings_numeric numeric;
    v_remainder numeric(14,3);
    v_award numeric(14,2);

    v_group_node_id uuid;
    v_is_grouped boolean := false;
    v_hierarchy_valid boolean := false;

    v_idempotency_key text;

BEGIN

    -- Lock check-in.
    SELECT *
      INTO v_checkin
      FROM public.habit_checkins
     WHERE id = p_habit_checkin_id
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Check-in not found';
    END IF;

    IF v_checkin.status <> 'completed' THEN
        RAISE EXCEPTION
            'Only completed check-ins can earn tokens';
    END IF;

    -- Lock habit-program link.
    SELECT hp.*
      INTO v_habit_program
      FROM public.habit_programs hp
     WHERE hp.id = v_checkin.habit_program_id
     FOR UPDATE;

    IF NOT FOUND OR v_habit_program.status <> 'active' THEN
        RAISE EXCEPTION
            'Habit-program link does not exist or is not active';
    END IF;

    SELECT h.*
      INTO v_habit
      FROM public.habits h
     WHERE h.id = v_habit_program.habit_id;

    IF NOT FOUND OR v_habit.status <> 'active' THEN
        RAISE EXCEPTION
            'Habit does not exist or is not active';
    END IF;

    SELECT p.*
      INTO v_program
      FROM public.programs p
     WHERE p.id = v_habit_program.program_id;

    IF NOT FOUND OR v_program.status <> 'active' THEN
        RAISE EXCEPTION
            'Program does not exist or is not active';
    END IF;

    -- Validate activity ownership.
    IF v_habit.owner_type = 'personal' THEN

        IF v_checkin.activity_owner_person_id
           IS DISTINCT FROM v_habit.owner_person_id THEN

            RAISE EXCEPTION
                'Check-in activity owner does not match the personal habit owner';

        END IF;

    ELSIF v_checkin.activity_owner_person_id IS NOT NULL THEN

        RAISE EXCEPTION
            'Shared habit check-in must not set activity_owner_person_id';

    END IF;

    -- Process applicable rules.
    FOR v_rule IN

        SELECT r.*
          FROM public.habit_rules r
         WHERE r.habit_program_id = v_habit_program.id
           AND r.is_active = true
           AND r.effective_from <= v_checkin.activity_date
           AND (
                r.effective_until IS NULL
                OR r.effective_until > v_checkin.activity_date
           )
         ORDER BY r.priority, r.created_at

    LOOP

        -- Retry protection.
        SELECT e.*
          INTO v_existing
          FROM public.habit_rule_evaluations e
         WHERE e.habit_checkin_id = v_checkin.id
           AND e.habit_rule_id = v_rule.id;

        IF FOUND THEN

            evaluated_rule_id := v_existing.habit_rule_id;
            metric_value := v_existing.metric_value;
            threshold_crossings := v_existing.threshold_crossings;
            tokens_awarded := v_existing.tokens_awarded;
            wallet_transaction_id := v_existing.wallet_transaction_id;

            RETURN NEXT;
            CONTINUE;

        END IF;

        -- Detect explicit grouped rule linkage.
        SELECT g.id
          INTO v_group_node_id
          FROM public.habit_rule_groups g
         WHERE g.habit_program_id = v_habit_program.id
           AND g.habit_rule_id = v_rule.id
           AND g.node_type = 'rule';

        v_is_grouped := FOUND;

        -- Validate the complete hierarchy.
        -- Every node must be active and the chain must
        -- reach a valid root group.
        IF v_is_grouped THEN

            WITH RECURSIVE ancestry AS (

                SELECT
                    g.id,
                    g.parent_group_id,
                    g.node_type,
                    g.is_active,
                    ARRAY[g.id] AS visited_path

                FROM public.habit_rule_groups g

                WHERE g.id = v_group_node_id
                  AND g.habit_program_id = v_habit_program.id

                UNION ALL

                SELECT
                    parent.id,
                    parent.parent_group_id,
                    parent.node_type,
                    parent.is_active,
                    ancestry.visited_path || parent.id

                FROM public.habit_rule_groups parent

                JOIN ancestry
                  ON parent.id = ancestry.parent_group_id
                 AND parent.habit_program_id = v_habit_program.id

                WHERE NOT (
                    parent.id = ANY(ancestry.visited_path)
                )

            )

            SELECT
                COALESCE(bool_and(a.is_active), false)
                AND
                COALESCE(
                    bool_or(
                        a.parent_group_id IS NULL
                        AND a.node_type = 'group'
                    ),
                    false
                )

            INTO v_hierarchy_valid

            FROM ancestry a;

            -- Skip inactive or invalid hierarchy.
            -- No progress or achievement is generated.
            IF NOT v_hierarchy_valid THEN
                CONTINUE;
            END IF;

        END IF;

        -- Read metric configuration.
        v_metric := v_rule.rule_config ->> 'metric';

        v_threshold :=
            NULLIF(v_rule.rule_config ->> 'threshold', '')::numeric;

        IF v_metric IS NULL
           OR v_metric NOT IN (
                'count',
                'duration_seconds',
                'quantity'
           ) THEN

            RAISE EXCEPTION
                'Unsupported or missing metric "%" for habit rule %',
                v_metric,
                v_rule.id;

        END IF;

        IF v_threshold IS NULL OR v_threshold <= 0 THEN

            RAISE EXCEPTION
                'Rule % must define a positive rule_config.threshold',
                v_rule.id;

        END IF;

        -- Legacy rules still require positive individual rewards.
        -- Grouped leaves intentionally have reward_tokens = 0.
        IF NOT v_is_grouped AND v_rule.reward_tokens <= 0 THEN

            RAISE EXCEPTION
                'Legacy rule % must define reward_tokens greater than zero',
                v_rule.id;

        END IF;

        -- Calculate metric value.
        IF v_metric = 'count' THEN

            v_metric_value := 1;

        ELSIF v_metric = 'duration_seconds' THEN

            v_metric_value :=
                COALESCE(v_checkin.duration_seconds, 0);

        ELSE

            v_metric_value :=
                COALESCE(v_checkin.quantity_value, 0);

        END IF;

        IF v_metric_value < 0 THEN
            RAISE EXCEPTION
                'Check-in metric cannot be negative';
        END IF;

        -- Initialize progress.
        INSERT INTO public.habit_rule_progress (
            habit_rule_id,
            habit_program_id,
            accumulated_value,
            total_tokens_awarded
        )
        VALUES (
            v_rule.id,
            v_habit_program.id,
            0,
            0
        )
        ON CONFLICT (habit_rule_id) DO NOTHING;

        SELECT *
          INTO v_progress
          FROM public.habit_rule_progress
         WHERE habit_rule_id = v_rule.id
         FOR UPDATE;

        IF v_progress.habit_program_id
           IS DISTINCT FROM v_habit_program.id THEN

            RAISE EXCEPTION
                'Rule progress belongs to an unexpected habit program';

        END IF;

        -- Calculate progress and threshold crossings.
        v_progress_before := v_progress.accumulated_value;

        v_progress_after :=
            v_progress_before + v_metric_value;

        v_crossings_numeric :=
            floor(v_progress_after / v_threshold);

        -- Limit grouped achievement generation.
        IF v_is_grouped AND v_crossings_numeric > 1000 THEN

            RAISE EXCEPTION
                'Grouped rule % exceeds maximum 1000 achievement units per check-in',
                v_rule.id;

        END IF;

        IF v_crossings_numeric > 2147483647 THEN

            RAISE EXCEPTION
                'Rule % exceeds maximum integer threshold crossings',
                v_rule.id;

        END IF;

        v_crossings := v_crossings_numeric::integer;

        v_remainder :=
            mod(v_progress_after, v_threshold);

        -- Grouped leaves never award individual tokens.
        IF v_is_grouped THEN

            v_award := 0;

        ELSE

            v_award :=
                v_crossings * v_rule.reward_tokens;

        END IF;

        v_transaction.id := NULL;

        -- Preserve legacy wallet reward processing.
        IF v_award > 0 THEN

            IF v_habit.owner_type = 'shared' THEN

                SELECT w.*
                  INTO v_wallet
                  FROM public.wallets w
                 WHERE w.program_id = v_habit_program.program_id
                   AND w.owner_type = 'shared'
                   AND w.is_active = true
                 FOR UPDATE;

            ELSE

                SELECT w.*
                  INTO v_wallet
                  FROM public.wallets w
                 WHERE w.program_id = v_habit_program.program_id
                   AND w.owner_type = 'personal'
                   AND w.owner_person_id = v_habit.owner_person_id
                   AND w.is_active = true
                 FOR UPDATE;

            END IF;

            IF NOT FOUND THEN

                RAISE EXCEPTION
                    'No active wallet configured for habit % in program %',
                    v_habit.id,
                    v_habit_program.program_id;

            END IF;

            v_idempotency_key :=
                'habit-checkin:' || v_checkin.id::text ||
                ':rule:' || v_rule.id::text;

            SELECT *
              INTO v_transaction
              FROM public.post_wallet_transaction(
                  p_wallet_id := v_wallet.id,
                  p_transaction_type := 'earn',
                  p_amount := v_award,
                  p_source_type := 'habit_rule',
                  p_source_id := v_checkin.id,
                  p_actor_person_id := p_actor_person_id,
                  p_note :=
                      'Automatic token reward from habit rule: ' ||
                      v_rule.rule_name,
                  p_idempotency_key := v_idempotency_key,
                  p_linked_transaction_id := NULL
              );

        END IF;

        -- Update cumulative progress.
        UPDATE public.habit_rule_progress
           SET accumulated_value = v_remainder,
               total_tokens_awarded =
                   total_tokens_awarded + v_award,
               last_checkin_at = v_checkin.activity_date,
               updated_at = now()
         WHERE habit_rule_id = v_rule.id;

        -- Insert rule evaluation.
        INSERT INTO public.habit_rule_evaluations (
            habit_checkin_id,
            habit_rule_id,
            habit_program_id,
            metric,
            metric_value,
            threshold,
            progress_before,
            progress_after,
            threshold_crossings,
            tokens_awarded,
            wallet_transaction_id
        )
        VALUES (
            v_checkin.id,
            v_rule.id,
            v_habit_program.id,
            v_metric,
            v_metric_value,
            v_threshold,
            v_progress_before,
            v_progress_after,
            v_crossings,
            v_award,
            v_transaction.id
        );

        -- Generate one achievement per threshold crossing.
        IF v_is_grouped AND v_crossings > 0 THEN

            INSERT INTO public.habit_rule_achievements (
                node_id,
                habit_program_id,
                source_checkin_id,
                achievement_kind,
                unit_no,
                activity_date,
                processed_at
            )
            SELECT
                v_group_node_id,
                v_habit_program.id,
                v_checkin.id,
                'rule',
                units.unit_no,
                v_checkin.activity_date,
                now()
            FROM generate_series(
                1,
                v_crossings
            ) AS units(unit_no);

        END IF;

        -- Return existing function contract.
        evaluated_rule_id := v_rule.id;
        metric_value := v_metric_value;
        threshold_crossings := v_crossings;
        tokens_awarded := v_award;
        wallet_transaction_id := v_transaction.id;

        RETURN NEXT;

    END LOOP;

END;

$function$;

COMMIT;
