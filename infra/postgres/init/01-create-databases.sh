#!/bin/bash
# One shared Postgres instance, one database per service (logical ownership stays
# separate even sharing a container locally) — matches each service's
# src/main/resources/application.yml datasource credentials exactly.
set -e

create_service_db() {
	local db=$1
	local user=$2
	local password=$3
	psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" <<-EOSQL
		CREATE USER $user WITH PASSWORD '$password';
		CREATE DATABASE $db OWNER $user;
	EOSQL
}

create_service_db "order_db" "order_service" "order_service"
create_service_db "returns_db" "returns_service" "returns_service"
create_service_db "refund_db" "refund_service" "refund_service"
create_service_db "knowledge_db" "knowledge_service" "knowledge_service"
create_service_db "assistant_db" "assistant_service" "assistant_service"
create_service_db "audit_db" "audit_service" "audit_service"

# CREATE EXTENSION needs superuser (or explicit pg_create_ext_wo_superuser
# membership) — knowledge_service, a plain non-superuser owner, gets "permission
# denied" trying to do this itself (confirmed by actually running it against this
# image, not assumed: it only "worked" in Testcontainers because
# PostgreSQLContainer.withUsername() makes that name the container's own bootstrap
# superuser, which isn't true of a normal CREATE USER role here). So $POSTGRES_USER
# (the real superuser) creates it once, up front; knowledge-service's own
# initialize-schema:true then finds it already present and just builds its table.
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "knowledge_db" <<-EOSQL
	CREATE EXTENSION IF NOT EXISTS vector;
EOSQL
