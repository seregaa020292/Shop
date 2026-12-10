# Marketplace B2B (dropshipping, geo-restricted) — архитектура, шаг 1: happy path

Документация без имплементации: контексты, сущности, таблицы, эндпоинты, CQRS-хэндлеры.

* `docs/ARCHITECTURE.md` — главный документ: bounded contexts, агрегаты, схема БД, таблица «эндпоинт → хэндлер → команда/запрос», ADR-конспект.
* `docs/adr/ADR-001..006` — обоснования ключевых решений.
* `db/migrations/0001_init.up.sql` — DDL PostgreSQL (схемы по контекстам, индексы, CHECK-констрейнты статусов).
* `api/openapi/marketplace.yaml` — Swagger/OpenAPI 3.0 контракт (20 операций happy path).

Следующие шаги (не в работе): негативные кейсы, имплементация.
