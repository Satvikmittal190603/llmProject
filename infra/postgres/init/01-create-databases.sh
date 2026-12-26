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
# knowledge-service creates its own `vector` extension at startup
# (spring.ai.vectorstore.pgvector.initialize-schema: true) — pgvector is a
# trusted extension, so its own DB-owner role can install it without being
# superuser. Already proven to work this exact way in its Testcontainers tests.
create_service_db "knowledge_db" "knowledge_service" "knowledge_service"
