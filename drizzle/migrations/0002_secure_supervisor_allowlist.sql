CREATE TABLE public.supervisor_email_allowlist (
  email text PRIMARY KEY,
  created_by uuid DEFAULT auth.uid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT supervisor_email_allowlist_gmail_email_check
    CHECK (email = lower(btrim(email)) AND email ~ '^[a-z0-9._%+-]+@gmail[.]com$')
);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.supervisor_email_allowlist TO authenticated;
GRANT ALL ON public.supervisor_email_allowlist TO service_role;
ALTER TABLE public.supervisor_email_allowlist ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Coordinator manages supervisor email allowlist"
  ON public.supervisor_email_allowlist FOR ALL TO authenticated
  USING (public.has_role((select auth.uid()), 'admin'::public.app_role))
  WITH CHECK (public.has_role((select auth.uid()), 'admin'::public.app_role));

CREATE OR REPLACE FUNCTION public.enforce_supervisor_allowlist_limit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  current_count integer;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.email = OLD.email THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('supervisor-email-allowlist-cap')::bigint);

  IF TG_OP = 'UPDATE' THEN
    SELECT count(*) INTO current_count
    FROM public.supervisor_email_allowlist
    WHERE email <> OLD.email;
  ELSE
    SELECT count(*) INTO current_count
    FROM public.supervisor_email_allowlist;
  END IF;

  IF current_count >= 2 THEN
    RAISE EXCEPTION 'At most two Supervisor Gmail addresses may be authorized.';
  END IF;

  RETURN NEW;
END;
$$;
CREATE TRIGGER supervisor_allowlist_limit
  BEFORE INSERT OR UPDATE OF email ON public.supervisor_email_allowlist
  FOR EACH ROW EXECUTE FUNCTION public.enforce_supervisor_allowlist_limit();

CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role public.app_role)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.user_roles ur
    WHERE ur.user_id = _user_id
      AND ur.role = _role
      AND (
        _role <> 'supervisor'::public.app_role
        OR EXISTS (
          SELECT 1
          FROM auth.users u
          JOIN public.supervisor_email_allowlist a
            ON a.email = lower(btrim(u.email))
          WHERE u.id = _user_id
            AND u.email_confirmed_at IS NOT NULL
        )
      )
  )
$$;
REVOKE EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.guard_user_role_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  authorized boolean;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.role = 'admin'::public.app_role THEN
      RAISE EXCEPTION 'Coordinator accounts cannot be removed.';
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.role = 'admin'::public.app_role THEN
    RAISE EXCEPTION 'Coordinator accounts cannot be changed.';
  END IF;

  IF NEW.role = 'supervisor'::public.app_role THEN
    SELECT EXISTS (
      SELECT 1
      FROM auth.users u
      JOIN public.supervisor_email_allowlist a
        ON a.email = lower(btrim(u.email))
      WHERE u.id = NEW.user_id
        AND u.email_confirmed_at IS NOT NULL
    ) INTO authorized;

    IF NOT authorized THEN
      RAISE EXCEPTION 'Supervisor access requires a verified, Coordinator-approved Gmail address.';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_user_role_changes
  BEFORE INSERT OR UPDATE OR DELETE ON public.user_roles
  FOR EACH ROW EXECUTE FUNCTION public.guard_user_role_changes();

CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.profiles(id, full_name, email, department, reg_number)
  VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data->>'full_name', split_part(NEW.email, '@', 1)),
    NEW.email,
    NEW.raw_user_meta_data->>'department',
    NEW.raw_user_meta_data->>'reg_number'
  );

  -- Signup metadata is untrusted; every new account starts as a student.
  INSERT INTO public.user_roles(user_id, role)
  VALUES (NEW.id, 'student'::public.app_role)
  ON CONFLICT (user_id, role) DO NOTHING;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.grant_authorized_supervisor_role()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.email_confirmed_at IS NOT NULL
     AND EXISTS (
       SELECT 1
       FROM public.supervisor_email_allowlist a
       WHERE a.email = lower(btrim(NEW.email))
     ) THEN
    INSERT INTO public.user_roles(user_id, role)
    VALUES (NEW.id, 'supervisor'::public.app_role)
    ON CONFLICT (user_id, role) DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.grant_authorized_supervisor_role() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.grant_authorized_supervisor_role() TO service_role;
CREATE TRIGGER on_auth_user_insert_grant_supervisor
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.grant_authorized_supervisor_role();
CREATE TRIGGER on_auth_user_verification_grant_supervisor
  AFTER UPDATE OF email, email_confirmed_at ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.grant_authorized_supervisor_role();

CREATE OR REPLACE FUNCTION public.grant_supervisor_for_authorized_email()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.user_roles(user_id, role)
  SELECT u.id, 'supervisor'::public.app_role
  FROM auth.users u
  WHERE lower(btrim(u.email)) = NEW.email
    AND u.email_confirmed_at IS NOT NULL
  ON CONFLICT (user_id, role) DO NOTHING;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.grant_supervisor_for_authorized_email() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.grant_supervisor_for_authorized_email() TO service_role;
CREATE TRIGGER on_supervisor_email_authorized
  AFTER INSERT OR UPDATE OF email ON public.supervisor_email_allowlist
  FOR EACH ROW EXECUTE FUNCTION public.grant_supervisor_for_authorized_email();

CREATE OR REPLACE FUNCTION public.list_supervisors()
RETURNS TABLE(id uuid, full_name text, department text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p.id, p.full_name, p.department
  FROM public.profiles p
  JOIN public.user_roles r ON r.user_id = p.id AND r.role = 'supervisor'::public.app_role
  JOIN auth.users u ON u.id = p.id AND u.email_confirmed_at IS NOT NULL
  JOIN public.supervisor_email_allowlist a ON a.email = lower(btrim(u.email))
  ORDER BY p.full_name
$$;