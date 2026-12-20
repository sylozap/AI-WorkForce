# Система, границы модулей и решения

## C4 · Контекст

```mermaid
flowchart LR
    Owner[Владелец и администратор] -->|Настройки| AW[AI Workforce]
    Staff[Оператор и наблюдатель] -->|Обращения и расписание| AW
    User[Клиент] <--> TG[Telegram]
    TG <--> AW
    Root[Администратор платформы] -->|Состояние и блокировки| AW
    AW -->|Отфильтрованный контекст| Groq[Groq]
    AW -->|Письма авторизации| Mail[Почтовый сервер]
```

## C4 · Контейнеры

```mermaid
flowchart TB
    SPA[React SPA] <-->|REST и SSE, один origin| API[FastAPI]
    API -->|Сессии, команды и чтение| PG[(PostgreSQL)]
    Worker[Python worker] <-->|Задания, события и результаты| PG
    Worker -->|LangChain| Model[Mock или Groq]
    Poller[Telegram polling] <-->|Приватные обновления| Bot[Telegram API]
    Poller -->|Inbox и cursor| PG
    Worker -->|Исходящие сообщения| Bot
    Worker --> SMTP[Mailpit]
    API -.->|Позже HTTPS webhook| Ingress[Адаптер входящих событий]
    Ingress --> PG
```

Один код backend и один образ. Разные команды запускают HTTP, обработчик заданий и при необходимости poller. В разработке Vite проксирует /api. Для TXT и MD достаточно ограниченного текста в БД. Бинарные форматы потребуют отдельного порта BlobStore. Сервис живёт, пока работает ноутбук. Круглосуточный SLA локальная демонстрация не обещает.

## C4 · Компоненты и зависимости

```mermaid
flowchart LR
    HTTP[FastAPI routers] --> Use[Сценарии приложения]
    TG[Telegram adapter] --> Intake[Приём события]
    Intake --> Conv[Conversations]
    Use --> Access[Identity и Tenancy]
    Use --> Conv
    Use --> Biz[Catalog, CRM, Booking]
    Conv -->|TurnRequested| Jobs[(Фоновые задания)]
    Jobs --> Runtime[Обработчик хода]
    Runtime --> Config[Agents]
    Runtime --> Graph[LangGraph]
    Graph --> Model[Порт ChatProvider]
    Graph --> Policy[ToolPolicy и Registry]
    Policy --> Knowledge[Knowledge]
    Policy --> Biz
    Runtime --> Conv
    Conv -->|MessageReady| Out[(Outbox)]
    Out --> Delivery[Доставка в канал]
```

Стрелка вызова идёт к публичному контракту модуля. События проходят через PostgreSQL. Связи на рисунке показывают направление данных, конкретные адаптеры внедряются в composition root.

| Модуль | Владеет данными | Публичные операции и события |
|---|---|---|
| identity | users, sessions, auth_tokens | register, verify, resolve_session, revoke, reset |
| tenancy | organizations, memberships, invitations | create_workspace, require_permission, accept_invitation, suspend |
| agents | agents, agent_versions, version_bases | publish, resolve_snapshot, disable, AgentPublished |
| knowledge | knowledge_bases, documents, chunks | ingest, reindex, retrieve, revoke, DocumentReady |
| catalog | services, resources, resource_services, working_windows, exceptions | quote, eligible_resources, change_hours |
| crm | customers, identities | resolve_external, update_contact, update_notes |
| booking | appointments, appointment_events | slots, book, move, cancel, transition, AppointmentChanged |
| conversations | conversations, messages, handoffs, proposals | receive, claim, release, approve, finish_turn, MessageReady |
| channels | bots, inbox, outbox | connect, ingest_update, enqueue_delivery, mark_delivery |
| runtime | runs, tool_calls, usage, budgets | run_turn, dispatch_tool, reserve_budget, settle |
| playground | playgrounds | preview, simulate, reset. Собственный журнал в изолированном состоянии |
| operations | jobs, audit, idempotency, events, provider_flags | claim_job, emit, replay, platform_health |
| reporting | Проекции из публичных запросов | dashboard, usage_summary, error_counts |

Вызов инструмента создаёт команду приложения. Обработчик координирует модули в одном Unit of Work. Booking не импортирует LangGraph, ORM другого модуля или Telegram. Обычный CRUD допускает простой сервис с репозиторием. Разделять домен и инфраструктуру в первую очередь в booking, runtime, tenancy и conversations. Для отчётов допустимы отдельные SQL-проекции только для чтения под RLS.

## Целевая структура монорепозитория

```text
backend/
  pyproject.toml, uv.lock, alembic.ini
  migrations/versions/
  src/workforce/
    bootstrap/             # контейнер зависимостей, настройки, точки запуска
    shared/                # Clock, Actor, TenantId, UoW, типы ошибок
    modules/
      booking/
        domain/            # интервалы, стоимость, состояния
        application/       # book.py, move.py, ports.py
        infrastructure/    # SQLAlchemy, маппинг ошибок
        api/               # DTO и роутер
        public.py          # доступные другим модулям команды и типы
      ...                  # остальные модули по таблице
  tests/{unit,integration,contract,evals}/
frontend/
  src/{app,pages,features,entities,shared}/
  src/shared/{api,ui,i18n}/
  e2e/
infrastructure/            # Compose, запуск, резервное копирование
.github/workflows/
docs/
```

Python, uv, FastAPI, Pydantic, SQLAlchemy 2 async, psycopg 3 и Alembic. Один AsyncSession на единицу работы. React + Vite + TypeScript strict, React Router, TanStack Query, React Hook Form + Zod, Tailwind и shadcn/ui. Контракты TypeScript генерируются из OpenAPI. Состояние фильтров в URL, данные сервера в Query, локальный черновик в форме. Добавление глобального store требует конкретного потребителя.

## Жизненный цикл команды

1. HTTP-адаптер валидирует DTO, сессию и CSRF. Определяет пользователя и запрошенную организацию. Worker получает доверенную организацию из маршрута задания. Внешний идентификатор клиента разрешается адаптером канала.
2. Начать транзакцию. Для пользовательской команды проверить membership и статус компании через ограниченный механизм доступа. Установить локальный контекст RLS, повторно проверить право на действие. Для изменения проверить версию объекта.
3. Зарегистрировать ключ повтора. Домен проверяет правила, репозитории сохраняют результат, аудит и события через тот же UoW. Commit один раз. До commit ответ об успехе не публикуется.
4. После commit отдельный обработчик забирает работу. Внешние вызовы идут вне транзакции. При возврате сверяются срок аренды задания, статус агента, версия диалога и права. Ошибка актуальности отменяет применение результата.
5. API переводит доменные ошибки в стабильные коды. HTTP и Telegram используют общие команды и разные представления результата.

Подписки на события не открывают транзакцию на весь срок SSE. Воркер перечисляет активные tenant ID через узкий системный запрос. Для каждого tenant берёт ограниченную порцию jobs и outbox с RLS, в цикле меняет стартовую организацию. Внутренние события и очередь Telegram разделены. Таблица events питает SSE, jobs выполняет работу, outbox доставляет сообщения. Не отправлять письмо с паролем или токеном через универсальный открытый payload задания.

## Реестр архитектурных решений

| ADR | Решение и причина | Цена и сигнал пересмотра |
|---|---|---|
| 01 | Модульный монолит. Запись, подтверждение и история фиксируются атомарно | Единый релиз. Выделять процесс в сервис при измеримой разнице нагрузки или владельцев |
| 02 | Общая БД, составные FK и RLS. Подходит для локального запуска | Нужны проверки контекста соединений. Отдельная БД при договорном требовании изоляции |
| 03 | Серверные непрозрачные сессии. Отзыв сразу влияет на кабинет | Запрос к БД. Пересмотреть при появлении внешних API-клиентов |
| 04 | PostgreSQL для заданий и outbox. Нет потери события между commit и enqueue | Контролировать задержку очереди, vacuum и размер таблиц. Брокер после измерений |
| 05 | LangGraph управляет ходом, LangChain адаптирует модели. Бизнес-состояние в обычных таблицах | Явный код переходов. Checkpointer понадобится при длительном возобновляемом графе |
| 06 | Короткие транзакции и ограничение GiST для бронирования | Требуется btree_gist. Несколько одновременных ресурсов потребуют allocations |
| 07 | Неизменяемая публикация плюс актуальные ограничения | Хранить версии. Запрет инструмента или источника должен вступать в силу для старого хода |
| 08 | SSE + REST. Команды идут через HTTP, обновления в одном направлении | Поддерживать курсор и переподключение. Перейти на WebSocket при необходимости двустороннего потока |
| 09 | Sandbox с отдельным хранилищем эффектов | Дополнительные адаптеры, тесты эквивалентности с бизнес-командами |
| 10 | Сначала FTS, метрики до embeddings | Теряются перефразы. Переход по результатам размеченной выборки |
| 11 | Один процесс polling на бота, webhook позже | Для публичных подключений потребуется HTTPS и безопасный маршрут |
| 12 | Минимальная системная панель с агрегатами | Поддержка без чтения текста. Аварийный доступ к содержимому требует отдельной процедуры |

При изменении решения добавить запись с причиной, альтернативами, миграцией и проверкой. Не переписывать историю принятого решения задним числом.
