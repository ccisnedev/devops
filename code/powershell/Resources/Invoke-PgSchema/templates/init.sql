-- Inicialización de la base <base>: lo que pgschema NO gestiona (roles, dueños,
-- esquemas y permisos de esquema). Idempotente. Lo ejecuta `Invoke-PgSchema -Bootstrap`
-- con el administrador de la instancia (PGINIT_USER), una vez por ambiente y cada vez
-- que este archivo cambie: `-Bootstrap -Plan` lo ensaya y lo deshace, `-Bootstrap -Apply`
-- lo aplica. Corre en una sola transacción que abre el cmdlet: no lleva BEGIN ni COMMIT.
--
-- Variables de psql (se definen en `init_vars` de pgschema.yaml):
--   deploy : rol de base de quien despliega (usuario IAM en la nube)
--   app    : rol de base con el que entra la aplicación (usuario IAM en la nube)
\set ON_ERROR_STOP on

SELECT format('CREATE ROLE %I NOLOGIN', r)
FROM unnest(ARRAY['<base>_owner', '<base>_app']) AS r
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r)
\gexec

-- En DEV los roles de acceso son locales y llevan contraseña; en la nube son
-- usuarios IAM que ya existen y no se les pone ninguna.
\if :{?deploy_password}
  SELECT format('CREATE ROLE %I LOGIN', :'deploy')
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'deploy')
  \gexec
  ALTER ROLE :"deploy" WITH LOGIN PASSWORD :'deploy_password';
\endif
\if :{?app_password}
  SELECT format('CREATE ROLE %I LOGIN', :'app')
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app')
  \gexec
  ALTER ROLE :"app" WITH LOGIN PASSWORD :'app_password';
\endif

-- Quien despliega actúa como el dueño en esta base: todo lo que crea queda a
-- nombre de <base>_owner, lo despliegue una persona o un job de CI.
GRANT <base>_owner TO CURRENT_USER;
GRANT <base>_owner TO :"deploy";
ALTER ROLE :"deploy" IN DATABASE <base> SET role = '<base>_owner';
GRANT <base>_app TO :"app";

SELECT format('CREATE SCHEMA IF NOT EXISTS %I AUTHORIZATION <base>_owner', s)
FROM unnest(ARRAY['<esquema_a>', '<esquema_b>']) AS s
\gexec

GRANT CONNECT ON DATABASE <base> TO <base>_app;
GRANT USAGE ON SCHEMA <esquema_a>, <esquema_b> TO <base>_app;
