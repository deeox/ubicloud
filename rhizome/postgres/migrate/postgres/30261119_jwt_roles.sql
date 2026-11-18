  /**
    * JWT auth roles.
    *
    * chpg_jwt is the group whose members authenticate by JWT (pg_hba matches
    * +chpg_jwt); granted without admin option, so only a superuser enrolls
    * members. The members inherit the console roles WITH SET FALSE, so a JWT
    * session cannot SET ROLE to the console role and assume its CREATEROLE,
    * and hold no CREATEROLE or SUPERUSER of their own; the admin keeps CREATEDB.
    */
DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'chpg_jwt') THEN CREATE ROLE chpg_jwt; END IF; END $$;
ALTER ROLE chpg_jwt WITH NOLOGIN NOCREATEDB NOCREATEROLE NOSUPERUSER;

DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'chpg_jwt_admin') THEN CREATE ROLE chpg_jwt_admin; END IF; END $$;
ALTER ROLE chpg_jwt_admin WITH LOGIN CREATEDB NOCREATEROLE NOSUPERUSER;
GRANT chpg_jwt TO chpg_jwt_admin;
GRANT chpg_console_admin TO chpg_jwt_admin WITH INHERIT TRUE, SET FALSE;

DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'chpg_jwt_readonly') THEN CREATE ROLE chpg_jwt_readonly; END IF; END $$;
ALTER ROLE chpg_jwt_readonly WITH LOGIN NOCREATEDB NOCREATEROLE NOSUPERUSER;
GRANT chpg_jwt TO chpg_jwt_readonly;
GRANT chpg_console_readonly TO chpg_jwt_readonly WITH INHERIT TRUE, SET FALSE;
