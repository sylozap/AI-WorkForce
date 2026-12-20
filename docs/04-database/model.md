# PostgreSQL · модель и проверка

[SQL-проект](schema.sql) описывает целевое состояние. Это исполняемая спецификация для чистой временной базы. В приложении переносить по одному модулю в ревизии Alembic с тестами. Политики GRANT, bootstrap регистрации и диспетчеризации, хранение ключей и бизнес-проверки создаются при реализации. В DDL права runtime специально не выданы.

```mermaid
erDiagram
    USERS ||--o{ SESSIONS : owns
    USERS ||--o{ MEMBERSHIPS : joins
    ORGANIZATIONS ||--|{ MEMBERSHIPS : includes
    ORGANIZATIONS ||--o{ AGENTS : employs
    AGENTS ||--o{ AGENT_VERSIONS : publishes
    AGENT_VERSIONS ||--o{ VERSION_BASES : uses
    KNOWLEDGE_BASES ||--o{ VERSION_BASES : attached
    KNOWLEDGE_BASES ||--o{ DOCUMENTS : contains
    DOCUMENTS ||--o{ CHUNKS : indexed
    AGENTS ||--o{ BOTS : handles
    BOTS ||--o{ INBOX : receives
    BOTS ||--o{ IDENTITIES : identifies
    CUSTOMERS ||--o{ IDENTITIES : has
    IDENTITIES ||--o{ CONVERSATIONS : starts
    CONVERSATIONS ||--o{ MESSAGES : contains
    CONVERSATIONS ||--o{ HANDOFFS : escalates
    CONVERSATIONS ||--o{ PROPOSALS : offers
    MESSAGES ||--o| RUNS : triggers
    RUNS ||--o{ TOOL_CALLS : dispatches
    RUNS o|--o{ USAGE : consumes
    PLAYGROUNDS o|--o{ USAGE : consumes
    MESSAGES ||--o| OUTBOX : delivers
    CUSTOMERS ||--o{ APPOINTMENTS : books
    SERVICES ||--o{ RESOURCE_SERVICES : requires
    RESOURCES ||--o{ RESOURCE_SERVICES : supports
    RESOURCE_SERVICES ||--o{ APPOINTMENTS : allocated
    APPOINTMENTS ||--|{ APPOINTMENT_EVENTS : changes
    APPOINTMENTS o|--o{ PROPOSALS : target
```

## Ключи и доверенные границы

Глобальны users, sessions, auth_tokens, organizations, provider_flags и platform_audit. Схема awf закрыта для PUBLIC. Обычным обработчикам организации запрещён произвольный SELECT глобальных таблиц. Транзакционный порт IdentityAccess получает собственное соединение с ограниченными правами или строго параметризованные функции с фиксированным search_path, без динамического SQL и без EXECUTE для PUBLIC. Отдельно проектировать доступы регистрации, чтения своих membership, маршрута бота, списка активных организаций и системных агрегатов. Для выбора tenant из URL сначала валидировать сессию, установить кандидатный контекст, затем проверять membership текущего пользователя и статус до любой бизнес-выборки. В воркере такой контекст даёт проверенный маршрут. Простой обход списка организаций не даёт прав пользователя.

У остальных таблиц PK (organization_id, id). Ссылки на tenant-данные несут оба поля. В JSON нет доверенных полномочий. Поля agent_versions.config и agents.draft проходят одну версионированную Pydantic-схему, опубликованные базы нормализуются в version_bases. Ссылки внутри task, snapshot, settings, payload разрешаются заново. Замена документа убирает предыдущую активную ревизию до успешной публикации. Статусы внешнего провайдера и модели в runs нормализует приложение. Уникальность активного владельца ограничивает максимум, минимум защищён командой приложения. Выдача номеров записей общая для БД, допустимы пропуски. Номер не является секретом или ключом доступа.

```sql
BEGIN;
SELECT set_config('awf.org', $1::text, true);
-- Далее параметризованные запросы в той же транзакции.
SELECT role FROM awf.memberships WHERE organization_id=awf.tenant() AND user_id=$1;
-- Нет membership или компания заблокирована — откат.
COMMIT;
```

Параметры фрагмента передаёт драйвер по отдельным подготовленным запросам. Вторая команда принимает UUID пользователя первым параметром при самостоятельном вызове. Роль без SUPERUSER, BYPASSRLS и владения объектами. Не применять постоянный SET на соединении из пула. Политики USING и WITH CHECK действуют также на фоновые процессы. Контекст не является защитой от произвольного SQL с правами приложения. См. [политики PostgreSQL](https://www.postgresql.org/docs/current/ddl-rowsecurity.html).

## Атомарность и восстановление

| Путь | Единый commit | Защита при повторе |
|---|---|---|
| Telegram poll | Все допустимые события пачки, запись об отказе для неподдерживаемых и next_offset | UNIQUE tenant + bot + update_id |
| Вход | identity, открытый диалог, message, job, processed_at | messages.inbox_id, частичный индекс открытого диалога |
| Команда кабинета | idempotency, изменения, события, аудит, сериализованный безопасный результат | tenant + actor + operation + key и SHA-256 канонического запроса с путём |
| Предложение | проверка nonce, автор и срок, изменение, история, результат, исходящее | proposal под lock и command_id для создания |
| Выполнение хода | run и статус lease, usage отдельно по попыткам, ответ с outbox в итоговом commit | UNIQUE message_id, attempt_id, dedup_key |
| Публикация | версия, version_bases, published_id, аудит | ревизия черновика и номер версии |
| Индексация | готовые фрагменты и переключение active_revision для той же revision | повтор ordinal, отклонение устаревшей задачи |

INSERT ключа повтора с ON CONFLICT DO NOTHING. При конфликте перечитать результат под READ COMMITTED, сравнить hash после проверки текущего доступа, вернуть прежний статус или 409 idempotency_mismatch. При rollback ключ отсутствует. Для первой организации использовать client UUID по [правилам домена](../03-domain/rules.md). Удаление временного HTTP-ключа не снимает долговременную уникальность command_id. После истечения HTTP-кэша неизвестные старые изменения сверять с ревизией ресурса.

## Индексы и рост

- GIN обслуживает поиск по body. Перед выдачей добавить tenant, опубликованные базы, статус и версию. Проверить EXPLAIN (ANALYZE, BUFFERS) с тысячами фрагментов в разных организациях.
- Частичный GiST на ресурс и полуоткрытый tstzrange защищает даже от двух независимых транзакций. Учитывается время уборки. Обоснование в [документации о диапазонах](https://www.postgresql.org/docs/current/rangetypes.html).
- Для списка обращений курсор (last_activity,id), для расписания (starts_at,id), для истории seq. Фильтры и направление входят в подписанный курсор. При смене фильтра начать заново.
- Внешние ключи PostgreSQL не создают автоматически все индексы ссылающейся стороны. Добавлять по фактическим планам запросов, особенно для очистки документов, назначения участника и поиска по агенту.
- Для событий SSE identity cursor не гарантирует порядок commit. Сериализовать выделение cursor по организации транзакционной advisory-блокировкой перед INSERT events в самом конце команды. Не брать после неё бизнес-блокировок. На пропуск истории отдавать reset и перечитывать проекцию.

## Воспроизведение

Нужны PostgreSQL с btree_gist, psql и Python 3. Указать PGHOST, PGPORT и PGUSER для отдельного тестового экземпляра. Для DDL и создания временной роли нужны соответствующие права. Запускать в пустой одноразовой БД. race.py оставляет тестовые строки.

```bash
export PGDATABASE=awf_schema_test
psql -X -v ON_ERROR_STOP=1 -f docs/04-database/schema.sql
psql -X -v ON_ERROR_STOP=1 -f docs/04-database/probe.sql
AWF_TEST_DATABASE=yes python3 docs/04-database/race.py
```

[Проверка политик](probe.sql) работает в транзакции с откатом под ролью awf_probe. [Конкурентный тест](race.py) ждёт реальной блокировки второго подключения, затем фиксирует первое и проверяет SQLSTATE 23P01 и одну строку. Эти проверки покрывают только базу. Повтор callback, работу HTTP, полномочия и поведение графа проверяют на следующих уровнях.
