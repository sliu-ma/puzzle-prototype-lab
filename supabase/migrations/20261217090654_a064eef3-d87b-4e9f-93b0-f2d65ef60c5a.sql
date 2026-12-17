-- 1) Anmeldebremse: nur mit Server-Nachweis aufrufbar
DROP FUNCTION IF EXISTS public.teacher_login_gate(text);
DROP FUNCTION IF EXISTS public.teacher_login_result(text, boolean);

CREATE FUNCTION public.teacher_login_gate(p_bucket text, p_server_hash text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_until timestamptz;
BEGIN
  PERFORM public.assert_teacher(p_server_hash);
  IF p_bucket IS NULL OR length(p_bucket) = 0 THEN
    RETURN 0;
  END IF;
  DELETE FROM public.teacher_login_attempts
   WHERE updated_at < now() - interval '1 day';
  SELECT blocked_until INTO v_until
    FROM public.teacher_login_attempts WHERE bucket = p_bucket;
  IF v_until IS NOT NULL AND v_until > now() THEN
    RETURN GREATEST(1, CEIL(EXTRACT(EPOCH FROM (v_until - now())))::integer);
  END IF;
  RETURN 0;
END;
$function$;

CREATE FUNCTION public.teacher_login_result(p_bucket text, p_ok boolean, p_server_hash text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_fails integer;
BEGIN
  PERFORM public.assert_teacher(p_server_hash);
  IF p_bucket IS NULL OR length(p_bucket) = 0 THEN
    RETURN;
  END IF;
  IF p_ok THEN
    DELETE FROM public.teacher_login_attempts WHERE bucket = p_bucket;
    RETURN;
  END IF;
  INSERT INTO public.teacher_login_attempts (bucket, fails, updated_at)
  VALUES (p_bucket, 1, now())
  ON CONFLICT (bucket) DO UPDATE
    SET fails = public.teacher_login_attempts.fails + 1,
        updated_at = now()
  RETURNING fails INTO v_fails;

  IF v_fails >= 5 THEN
    UPDATE public.teacher_login_attempts
       SET blocked_until = now() + (LEAST(v_fails - 4, 10) * interval '30 seconds')
     WHERE bucket = p_bucket;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.teacher_login_gate(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.teacher_login_result(text, boolean, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.teacher_login_gate(text, text) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.teacher_login_result(text, boolean, text) TO anon, authenticated, service_role;

-- 2) Runden in Planung geben nichts preis
CREATE OR REPLACE FUNCTION public.round_lookup(p_code text)
 RETURNS TABLE(code text, title text, status text, budget_min integer, started_at timestamp with time zone, path_count integer, branches jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT r.code,
         CASE WHEN r.status = 'planning' THEN '' ELSE r.title END,
         r.status,
         CASE WHEN r.status = 'planning' THEN 90 ELSE r.budget_min END,
         CASE WHEN r.status = 'planning' THEN NULL ELSE r.started_at END,
         CASE WHEN r.status = 'planning' THEN 1 ELSE r.path_count END,
         CASE WHEN r.status = 'planning' THEN '{}'::jsonb ELSE r.branches END
  FROM public.rounds r
  WHERE r.code = upper(btrim(p_code))
  LIMIT 1;
$function$;

-- 3) Rundenstand: Gruppen und Nachrichten nur für angemeldete Gruppen
CREATE OR REPLACE FUNCTION public.round_state(p_code text, p_team_id uuid, p_token_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_round public.rounds;
  v_exists boolean := false;
  v_variant text;
BEGIN
  SELECT * INTO v_round FROM public.rounds WHERE code = upper(btrim(p_code)) LIMIT 1;
  IF v_round.id IS NULL THEN
    RETURN jsonb_build_object('found', false);
  END IF;

  IF v_round.status = 'planning' THEN
    RETURN jsonb_build_object(
      'found', true,
      'code', v_round.code,
      'title', '',
      'status', v_round.status,
      'budgetMin', 90,
      'startedAt', NULL,
      'pathCount', 1,
      'branches', '{}'::jsonb,
      'variant', NULL,
      'teamExists', false,
      'teams', '[]'::jsonb,
      'messages', '[]'::jsonb
    );
  END IF;

  IF p_team_id IS NOT NULL AND p_token_hash IS NOT NULL THEN
    SELECT true, t.variant INTO v_exists, v_variant FROM public.teams t
    WHERE t.id = p_team_id AND t.round_id = v_round.id AND t.token_hash = p_token_hash;
  END IF;
  v_exists := COALESCE(v_exists, false);

  RETURN jsonb_build_object(
    'found', true,
    'code', v_round.code,
    'title', v_round.title,
    'status', v_round.status,
    'budgetMin', v_round.budget_min,
    'startedAt', v_round.started_at,
    'pathCount', COALESCE(v_round.path_count, 1),
    'branches', COALESCE(v_round.branches, '{}'::jsonb),
    'variant', v_variant,
    'teamExists', v_exists,
    'teams', CASE WHEN v_exists THEN COALESCE((
      SELECT jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'variant', t.variant) ORDER BY t.created_at)
      FROM public.teams t WHERE t.round_id = v_round.id
    ), '[]'::jsonb) ELSE '[]'::jsonb END,
    'messages', CASE WHEN v_exists THEN COALESCE((
      SELECT jsonb_agg(x ORDER BY x->>'createdAt')
      FROM (
        SELECT jsonb_build_object('id', m.id, 'body', m.body, 'createdAt', m.created_at) AS x
        FROM public.round_messages m
        WHERE m.round_id = v_round.id
          AND (m.team_id IS NULL OR m.team_id = p_team_id)
        ORDER BY m.created_at DESC
        LIMIT 20
      ) sub
    ), '[]'::jsonb) ELSE '[]'::jsonb END
  );
END;
$function$;

-- 4) Rangliste nur für Gruppen der Runde
DROP FUNCTION IF EXISTS public.round_leaderboard_data(text);

CREATE FUNCTION public.round_leaderboard_data(p_code text, p_team_id uuid, p_token_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_round public.rounds;
BEGIN
  SELECT * INTO v_round FROM public.rounds WHERE code = upper(btrim(p_code)) LIMIT 1;
  IF v_round.id IS NULL OR p_team_id IS NULL OR p_token_hash IS NULL THEN
    RETURN jsonb_build_object('found', false);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.teams t
    WHERE t.id = p_team_id AND t.round_id = v_round.id AND t.token_hash = p_token_hash
  ) THEN
    RETURN jsonb_build_object('found', false);
  END IF;

  RETURN jsonb_build_object(
    'found', true,
    'code', v_round.code,
    'title', v_round.title,
    'status', v_round.status,
    'budgetMin', v_round.budget_min,
    'teams', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'finished_at', t.finished_at))
      FROM public.teams t WHERE t.round_id = v_round.id
    ), '[]'::jsonb),
    'events', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'team_id', s.team_id, 'event_id', s.event_id, 'type', s.type, 'payload', s.payload))
      FROM public.score_events s
      JOIN public.teams t ON t.id = s.team_id
      WHERE t.round_id = v_round.id
        AND s.type IN ('stage_solved','badge_earned','hint_revealed','hearing_answer')
    ), '[]'::jsonb)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.round_leaderboard_data(text, uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.round_leaderboard_data(text, uuid, text) TO anon, authenticated, service_role;

-- 5) Punkte-Meldungen prüfen
CREATE OR REPLACE FUNCTION public.round_push_events(p_team_id uuid, p_token_hash text, p_events jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_hash text;
  v_started timestamptz;
  v_count integer;
BEGIN
  SELECT t.token_hash, r.started_at INTO v_hash, v_started
    FROM public.teams t JOIN public.rounds r ON r.id = t.round_id
   WHERE t.id = p_team_id;
  IF v_hash IS NULL OR p_token_hash IS NULL OR v_hash <> p_token_hash THEN
    RAISE EXCEPTION 'Team nicht bekannt.';
  END IF;
  IF p_events IS NULL OR jsonb_typeof(p_events) <> 'array' THEN
    RETURN 0;
  END IF;
  IF jsonb_array_length(p_events) > 400 THEN
    RAISE EXCEPTION 'Zu viele Ereignisse.';
  END IF;

  WITH src AS (
    SELECT
      e->>'id' AS event_id,
      e->>'type' AS type,
      e AS e,
      jsonb_strip_nulls(jsonb_build_object(
        'at',          CASE WHEN jsonb_typeof(e->'at') = 'number' THEN e->'at' END,
        'stage',       CASE WHEN jsonb_typeof(e->'stage') = 'number' THEN e->'stage' END,
        'durationSec', CASE WHEN jsonb_typeof(e->'durationSec') = 'number' THEN e->'durationSec' END,
        'badgeId',     CASE WHEN jsonb_typeof(e->'badgeId') = 'string' THEN to_jsonb(left(e->>'badgeId', 80)) END,
        'level',       CASE WHEN jsonb_typeof(e->'level') = 'number' THEN e->'level' END,
        'question',    CASE WHEN jsonb_typeof(e->'question') = 'number' THEN e->'question' END,
        'correct',     CASE WHEN jsonb_typeof(e->'correct') = 'boolean' THEN e->'correct' END,
        'attempt',     CASE WHEN jsonb_typeof(e->'attempt') = 'number' THEN e->'attempt' END,
        'note',        CASE WHEN jsonb_typeof(e->'note') = 'string' THEN to_jsonb(left(e->>'note', 200)) END,
        'messageId',   CASE WHEN jsonb_typeof(e->'messageId') = 'string' THEN to_jsonb(left(e->>'messageId', 60)) END,
        'cardsSeen',   CASE WHEN jsonb_typeof(e->'cardsSeen') = 'number' THEN e->'cardsSeen' END,
        'cardsTotal',  CASE WHEN jsonb_typeof(e->'cardsTotal') = 'number' THEN e->'cardsTotal' END
      )) AS payload
    FROM jsonb_array_elements(p_events) e
    WHERE jsonb_typeof(e) = 'object'
      AND jsonb_typeof(e->'id') = 'string'
      AND length(e->>'id') BETWEEN 1 AND 120
  ), ok AS (
    SELECT event_id, type, payload FROM src
    WHERE
      type IN ('hint_revealed','stage_scanned','hearing_attempt','help_requested','message_ack','input_read')
      OR (
        -- Punkte zählen erst nach dem Start, und pro Etappe, Abzeichen und Frage nur einmal.
        v_started IS NOT NULL AND (
          (type = 'stage_solved'
            AND (e->>'stage') ~ '^[1-6]$'
            AND jsonb_typeof(e->'durationSec') = 'number'
            AND (e->>'durationSec')::numeric >= 0
            AND event_id = 'stage_solved:' || (e->>'stage'))
          OR (type = 'badge_earned'
            AND jsonb_typeof(e->'badgeId') = 'string'
            AND (e->>'badgeId') ~ '^[a-z0-9-]{1,80}$'
            AND event_id = 'badge_earned:' || (e->>'badgeId'))
          OR (type = 'hearing_answer'
            AND (e->>'question') ~ '^[0-9]{1,2}$'
            AND (e->>'attempt') ~ '^[0-9]{1,2}$'
            AND jsonb_typeof(e->'correct') = 'boolean'
            AND event_id = 'hearing_answer:' || (e->>'attempt') || ':' || (e->>'question'))
        )
      )
  ), ins AS (
    INSERT INTO public.score_events (team_id, event_id, type, payload)
    SELECT p_team_id, event_id, type, payload FROM ok
    ON CONFLICT (team_id, event_id) DO NOTHING
    RETURNING 1
  )
  SELECT count(*)::integer INTO v_count FROM ins;

  RETURN COALESCE(v_count, 0);
END;
$function$;

-- 6) Abschluss nur nach gestarteter Runde und fünf gelösten Etappen
CREATE OR REPLACE FUNCTION public.round_finish(p_team_id uuid, p_token_hash text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_hash text;
  v_started timestamptz;
  v_solved integer;
BEGIN
  SELECT t.token_hash, r.started_at INTO v_hash, v_started
    FROM public.teams t JOIN public.rounds r ON r.id = t.round_id
   WHERE t.id = p_team_id;
  IF v_hash IS NULL OR p_token_hash IS NULL OR v_hash <> p_token_hash THEN
    RAISE EXCEPTION 'Team nicht bekannt.';
  END IF;
  IF v_started IS NULL THEN
    RETURN false;
  END IF;
  SELECT count(DISTINCT s.payload->>'stage')::integer INTO v_solved
    FROM public.score_events s
   WHERE s.team_id = p_team_id
     AND s.type = 'stage_solved'
     AND (s.payload->>'stage') IN ('1','2','3','4','5');
  IF COALESCE(v_solved, 0) < 5 THEN
    RETURN false;
  END IF;
  UPDATE public.teams
  SET finished_at = now()
  WHERE id = p_team_id AND finished_at IS NULL;
  RETURN true;
END;
$function$;