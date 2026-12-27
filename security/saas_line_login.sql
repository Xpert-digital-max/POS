-- No LINE account is granted SaaS access automatically.
CREATE TABLE public.saas_admin_line_users (
 channel_id text NOT NULL,line_uid text NOT NULL,display_name text NOT NULL DEFAULT '',
 active boolean NOT NULL DEFAULT true,approved_at timestamptz NOT NULL DEFAULT now(),approved_by text NOT NULL,
 PRIMARY KEY(channel_id,line_uid)
);
CREATE TABLE public.saas_admin_access_requests (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),channel_id text NOT NULL,line_uid text NOT NULL,display_name text NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(),last_seen_at timestamptz NOT NULL DEFAULT now(),UNIQUE(channel_id,line_uid)
);
CREATE TABLE public.saas_admin_sessions (
 token uuid PRIMARY KEY DEFAULT gen_random_uuid(),channel_id text NOT NULL,line_uid text NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(),expires_at timestamptz NOT NULL DEFAULT(now()+interval '2 hours'),revoked_at timestamptz,
 FOREIGN KEY(channel_id,line_uid) REFERENCES public.saas_admin_line_users(channel_id,line_uid)
);
ALTER TABLE public.saas_admin_line_users ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.saas_admin_access_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.saas_admin_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.saas_admin_line_users,public.saas_admin_access_requests,public.saas_admin_sessions FROM PUBLIC,anon,authenticated;
GRANT ALL ON public.saas_admin_line_users,public.saas_admin_access_requests,public.saas_admin_sessions TO service_role;
CREATE INDEX saas_admin_sessions_user ON public.saas_admin_sessions(channel_id,line_uid);
CREATE FUNCTION public.saas_open_line_session(p_channel text,p_uid text,p_name text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE u public.saas_admin_line_users;s public.saas_admin_sessions;r public.saas_admin_access_requests;
BEGIN
 IF p_channel!~'^[0-9]{5,20}$' OR p_uid!~'^U[0-9a-fA-F]{32}$' OR p_name IS NULL OR length(p_name)>100 THEN RAISE EXCEPTION 'Invalid verified LINE identity';END IF;
 SELECT * INTO u FROM public.saas_admin_line_users WHERE channel_id=p_channel AND line_uid=p_uid FOR UPDATE;
 IF NOT FOUND OR NOT u.active THEN
  INSERT INTO public.saas_admin_access_requests(channel_id,line_uid,display_name) VALUES(p_channel,p_uid,p_name)
  ON CONFLICT(channel_id,line_uid) DO UPDATE SET display_name=excluded.display_name,last_seen_at=now() RETURNING * INTO r;
  RETURN jsonb_build_object('state','pending','request_id',r.id,'display_name',r.display_name);
 END IF;
 UPDATE public.saas_admin_line_users SET display_name=p_name WHERE channel_id=p_channel AND line_uid=p_uid;
 INSERT INTO public.saas_admin_sessions(channel_id,line_uid) VALUES(p_channel,p_uid) RETURNING * INTO s;
 RETURN jsonb_build_object('state','authenticated','session_token','line-session:'||s.token,'expires_at',s.expires_at,'display_name',p_name);
END $$;
CREATE FUNCTION public.saas_line_session_info(p_credential text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE result jsonb;
BEGIN
 SELECT jsonb_build_object('state','authenticated','display_name',u.display_name,'expires_at',s.expires_at) INTO result
 FROM public.saas_admin_sessions s JOIN public.saas_admin_line_users u USING(channel_id,line_uid)
 WHERE 'line-session:'||s.token=p_credential AND s.revoked_at IS NULL AND s.expires_at>now() AND u.active;
 IF result IS NULL THEN RAISE EXCEPTION 'Session expired or access revoked';END IF;
 RETURN result;
END $$;
CREATE FUNCTION public.saas_revoke_line_session(p_credential text) RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 UPDATE public.saas_admin_sessions SET revoked_at=coalesce(revoked_at,now()) WHERE 'line-session:'||token=p_credential;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.saas_open_line_session(text,text,text),public.saas_line_session_info(text),public.saas_revoke_line_session(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.saas_open_line_session(text,text,text),public.saas_line_session_info(text),public.saas_revoke_line_session(text) TO service_role;
-- Preserve the existing public verifier and PIN fallback. Its established SECURITY
-- DEFINER boundary is needed to inspect the private credentials from legacy RPCs.
-- No new privileged callable verifier is exposed.
CREATE OR REPLACE FUNCTION public.verify_admin_pin(p_pin text) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_hash text;
BEGIN
 IF left(coalesce(p_pin,''),13)='line-session:' THEN
  RETURN EXISTS(SELECT 1 FROM public.saas_admin_sessions s JOIN public.saas_admin_line_users u USING(channel_id,line_uid)
   WHERE 'line-session:'||s.token=p_pin AND s.revoked_at IS NULL AND s.expires_at>now() AND u.active);
 END IF;
 SELECT pin_hash INTO v_hash FROM public.admin_settings WHERE id=1;
 IF p_pin IS NULL OR v_hash IS NULL OR v_hash<>extensions.crypt(p_pin,v_hash) THEN PERFORM pg_sleep(1.5);RETURN false;END IF;
 RETURN true;
END $$;
NOTIFY pgrst,'reload schema';
