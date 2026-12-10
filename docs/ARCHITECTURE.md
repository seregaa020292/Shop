# Архитектура мульти-вендорного маркетплейса (dropshipping + гео-фильтрация, B2B)

**Статус:** Шаг 1 — happy path. Только архитектура: границы контекстов, сущности, таблицы, эндпоинты, хэндлеры (CQRS). Без имплементации. Негативные кейсы и реализация — следующие шаги.

---

## 1. Контексты (DDD Strategic Design)

Событийная буря (верхнеуровневая) дала следующие ограниченные контексты (Bounded Contexts). Каждый контекст — независимый модуль с собственной моделью; в Go это пакеты `internal/domain/<context>`, в БД — своя схема, при росте — выносимый в отдельный сервис.

| Контекст | Роль | Core / Supporting / Generic |
|---|---|---|
| **Identity** | Аутентификация юридических лиц и ИП, роли пользователей компании | Supporting |
| **Partner** | Поставщики (контрагенты-вендоры), договоры, реквизиты, службы доставки | Supporting |
| **Geo** | Города, склады поставщиков, покрытие витрины городами | Supporting |
| **Catalog** | Товары, карточки, прайс-листы поставщиков, сопоставление (matching) товаров | **Core** |
| **Pricing** | Актуальные цены/остатки как read-модель из свежих прайс-листов, наценка платформы | **Core** |
| **Order** | Заказы покупателя (юрлица), позиции, статусы, расчёт доступности на момент заказа | **Core** |
| **Fulfillment** | Отгрузка: силами поставщика (dropship) или через подключённую службу доставки (КИТ) | **Core** |
| **Document** | B2B-документооборот: счета, накладные, УПД | Supporting |
| **Integration** | Загрузка прайс-листов по алгоритму, шлюзы к API поставщиков и служб доставки | Infrastructure (Generic) |

### Почему ядро (Core) именно такое

Ценность бизнеса = «витрина с актуальными ценами/остатками там, где есть склад» + «заказ корректно доезжает до поставщика/доставки». Это Catalog+Pricing (актуальность данных) и Order+Fulfillment (исполнение). Identity/Geo/Partner/Document — поддерживающие, их можно менять/покупать без влияния на доменное ядро.

### Взаимодействие контекстов (Upstream/Downstream)

```
Partner ──┐
Geo ──────┼──> Catalog <── Integration (загрузчик прайс-листов)
          │      │
          v      v
        Pricing ─┴──> Order ──> Fulfillment ──> Document
                        ^            │
                        └── Integration (шлюзы поставщиков/КИТ)
```

* `Integration → Catalog`: прайс-лист — агрегат входа; после публикации генерируется событие `PriceListPublished`.
* `Catalog/Pricing → Order`: заказ читает снапшот цены/остатка (anti-corruption слой: Order не знает про формат прайс-листа поставщика).
* `Order → Fulfillment`: после подтверждения заказа создаётся отгрузка (shipment); маршрут «поставщик сам везёт» vs «служба доставки» решается политикой в Fulfillment.
* `Fulfillment/Order → Document`: документы генерируются из снапшотов заказа/отгрузки.

---

## 2. Clean Architecture (слои)

```
cmd/marketplace/main.go            // composition root (DI)
internal/
  platform/                        // config, logger, db, outbox, clock, ids
  domain/<ctx>/                    // ЯДРО: сущности, value objects, доменные события,
    ├── aggregate*.go              //   порты (репозитории, шлюзы) — БЕЗ зависимостей
    ├── events.go                  //   от HTTP/БД/фреймворков
    └── repository.go
  app/                             // ПРИЛОЖЕНИЕ: CQRS
    ├── command/<ctx>/*.go         //   CommandHandler'ы (thin-оркестрация агрегатов)
    ├── query/<ctx>/*.go           //   QueryHandler'ы (read-модели, SQL напрямую)
    └── port/                      //   входные порты (DTO команд/запросов)
  adapter/
    ├── http/<ctx>/handler.go      //   REST-хэндлеры: decode -> command/query -> encode
    ├── persistence/postgres/      //   репозитории + миграции (один файл на контекст)
    └── integration/               //   HTTP/XML клиенты поставщиков, КИТ
api/openapi/marketplace.yaml       // Swagger-контракт (source of truth для внешних API)
db/migrations/                     // SQL-миграции (golang-migrate)
docs/adr/                          // архитектурные решения
```

Правило зависимостей: `adapter → app → domain` (строго внутрь). Domain ничего не импортирует извне. Хэндлеры HTTP тонкие: валидация контракта → собрать команду/запрос → dispatch. Бизнес-инварианты живут только в агрегатах domain.

## 3. CQRS

* **Commands** (запись, идут через агрегаты): `ImportPriceList`, `PublishPriceList`, `SyncSupplierStock`, `CreateDraftOrder`, `ConfirmOrder`, `DispatchShipment`, `IssueDocument`…
* **Queries** (чтение, идут мимо агрегатов в read-модели/представления): `BrowseOffer`, `GetProductCard`, `ListOrders`, `TrackShipment`…
* Чтение для витрины обслуживает материализованное представление `offer_view` (обновляется outbox-событием `PriceListPublished`) — это даёт дешёвую гео-фильтрацию и гарантирует, что витрина видит только опубликованные данные.
* Запись в заказ фиксирует снапшоты (цена, город склада) — историческая неизменность документов B2B.

---

## 4. Агрегаты и сущности (domain model)

### Identity
* **Company** (агрегат): ИНН (уникален), тип (OOO/IP), статус верификации, реквизиты. *Только верифицированные юрлица/ИП могут создавать заказы — инвариант уровня доступа.*
* **User**: принадлежит Company, роль (buyer/admin).

### Partner
* **Supplier** (агрегат): наименование, контракт с платформой, режим отгрузки (`self-delivery` | `requires-carrier`), интеграционный профиль (формат прайса, endpoint).
* **Carrier** (агрегат): служба доставки (напр. КИТ), endpoint, учётные данные, покрытие.

### Geo
* **City** (агрегат-справочник): ФИАС-код, наименование, регион.
* **Warehouse**: склад поставщика, привязан к City. Покрытие = множество пар (supplier, city). Инвариант: товар виден в городе ⟺ у поставщика активный склад в этом городе.

### Catalog (Core)
* **Product** (агрегат): карточка платформы (наименование, бренд, характеристики, категория). Общая для всех поставщиков.
* **SupplierItem** (сущность внутри Supplier-маппинга / отдельный агрегат `ItemMapping`): соответствие «позиция прайса поставщика ↔ Product» (SKU поставщика → наш продукт). Результат матчинга прайс-листа.
* **PriceList** (агрегат): загрузка файла/фидa поставщика. Строки (`PriceListItem`): sku_supplier, price, stock_qty, warehouse_id. Жизненный цикл: `draft → validating → published → superseded`. Публикация атомарна — витрина переключается на новый лист целиком.

### Pricing (Core)
* **Offer** (read-модель, не агрегат): (supplier, product, city, price_effective = supplier_price × markup_policy, stock_qty, price_list_id, updated_at). Уникальность: один offer на (supplier, product, warehouse).

### Order (Core)
* **Order** (агрегат): покупатель (Company), город доставки (City), позиции `OrderItem` (product, qty, снапшот цены/поставщика), сумма, статусы.
  Машина состояний happy path: `DRAFT → CONFIRMED → IN_PRODUCTION(подтверждён поставщиком) → SHIPPED → DELIVERED → CLOSED`.
  Инварианты: все позиции принадлежат одному поставщику (при смешанной корзине заказ делится на supplier-orders — см. ADR-005); позиция подтверждается только если offer активен и остаток ≥ qty; город заказа ∈ покрытию склада поставщика.
* События: `OrderConfirmed`, `OrderItemsSplitBySupplier`.

### Fulfillment (Core)
* **Shipment** (агрегат): заказ, поставщик, carrier? (null если supplier self-delivery), способ (`supplier_direct` | `carrier_kit`), трек-номер, статусы `CREATED → HANDED_TO_CARRIER → IN_TRANSIT → DELIVERED`.
* Событие `ShipmentDelivered` → переводит Order в DELIVERED.

### Document (Supporting)
* **Document** (агрегат): тип (`invoice` счёт, `waybill` ТОРГ-12/накладная, `udp` УПД), номер, дата, ссылка на Order/Shipment, XML/PDF-представление, статус (`draft → issued → sent → confirmed`). Генерируется из снапшотов заказа — ретро-изменения заказа не ломают выпущенный документ.

---

## 5. Схема PostgreSQL

Одна база, схемы по контекстам (modular monolith → позже микросервисы). UUID v7 PK. Enforced FK между схемами разрешены на этапе 1 (единый деплой).

```sql
-- ===== identity =====
CREATE SCHEMA identity;
CREATE TABLE identity.company (            -- юридическое лицо / ИП
  id            uuid PRIMARY KEY,
  inn           varchar(12) NOT NULL UNIQUE,
  kpp           varchar(9),
  legal_name    text NOT NULL,
  entity_type   varchar(8) NOT NULL CHECK (entity_type IN ('ooo','ip')),     -- B2B-only
  status        varchar(16) NOT NULL DEFAULT 'unverified',  -- unverified|verified|blocked
  banking_info  jsonb,
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE identity."user" (
  id         uuid PRIMARY KEY,
  company_id uuid NOT NULL REFERENCES identity.company(id),
  email      citext NOT NULL UNIQUE,
  role       varchar(16) NOT NULL CHECK (role IN ('buyer','admin')),
  password_hash text NOT NULL
);

-- ===== partner =====
CREATE SCHEMA partner;
CREATE TABLE partner.supplier (
  id                uuid PRIMARY KEY,
  name              text NOT NULL,
  contract_number   text,
  fulfillment_mode  varchar(16) NOT NULL CHECK (fulfillment_mode IN ('self_delivery','requires_carrier')),
  integration_kind  varchar(16) NOT NULL CHECK (integration_kind IN ('xml','csv','http_api')),
  integration_cfg   jsonb NOT NULL,        -- endpoint, credentials ref, schedule cron
  is_active         boolean NOT NULL DEFAULT true
);
CREATE TABLE partner.carrier (
  id          uuid PRIMARY KEY,
  name        text NOT NULL,               -- напр. 'КИТ'
  api_base    text NOT NULL,
  cred_ref    text NOT NULL,               -- ссылка на секрет в vault, не секреты в БД
  is_active   boolean NOT NULL DEFAULT true
);

-- ===== geo =====
CREATE SCHEMA geo;
CREATE TABLE geo.city (
  id        uuid PRIMARY KEY,
  fias_code text UNIQUE,
  name      text NOT NULL,
  region    text NOT NULL
);
CREATE TABLE geo.warehouse (
  id           uuid PRIMARY KEY,
  supplier_id  uuid NOT NULL REFERENCES partner.supplier(id),
  city_id      uuid NOT NULL REFERENCES geo.city(id),
  address      text NOT NULL,
  is_active    boolean NOT NULL DEFAULT true,
  UNIQUE (supplier_id, city_id)            -- один склад поставщика на город (модель покрытия)
);

-- ===== catalog =====
CREATE SCHEMA catalog;
CREATE TABLE catalog.category (
  id uuid PRIMARY KEY, parent_id uuid REFERENCES catalog.category(id), name text NOT NULL
);
CREATE TABLE catalog.product (             -- карточка платформы
  id          uuid PRIMARY KEY,
  category_id uuid REFERENCES catalog.category(id),
  name        text NOT NULL,
  brand       text,
  attrs       jsonb NOT NULL DEFAULT '{}', -- характеристики
  unit        varchar(16) NOT NULL DEFAULT 'pcs',
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE catalog.supplier_item (       -- маппинг SKU поставщика -> продукт платформы
  id             uuid PRIMARY KEY,
  supplier_id    uuid NOT NULL REFERENCES partner.supplier(id),
  sku_supplier   text NOT NULL,
  product_id     uuid NOT NULL REFERENCES catalog.product(id),
  matched_by     varchar(8) NOT NULL CHECK (matched_by IN ('auto','manual')),
  UNIQUE (supplier_id, sku_supplier)
);
CREATE TABLE catalog.price_list (          -- загрузка прайса (агрегат)
  id           uuid PRIMARY KEY,
  supplier_id  uuid NOT NULL REFERENCES partner.supplier(id),
  source       varchar(16) NOT NULL CHECK (source IN ('file','feed','api')),
  status       varchar(16) NOT NULL CHECK (status IN ('draft','validating','published','superseded','rejected')),
  loaded_at    timestamptz NOT NULL DEFAULT now(),
  published_at timestamptz,
  checksum     text NOT NULL               -- защита от повторной загрузки одного файла
);
CREATE TABLE catalog.price_list_item (
  price_list_id uuid NOT NULL REFERENCES catalog.price_list(id),
  sku_supplier  text NOT NULL,
  price         numeric(12,2) NOT NULL CHECK (price >= 0),
  stock_qty     integer NOT NULL CHECK (stock_qty >= 0),
  warehouse_id  uuid NOT NULL REFERENCES geo.warehouse(id),
  PRIMARY KEY (price_list_id, sku_supplier)
);

-- ===== pricing (read-модель витрины, обновляется consumer'ом outbox) =====
CREATE SCHEMA pricing;
CREATE TABLE pricing.offer (
  supplier_id   uuid NOT NULL,
  product_id    uuid NOT NULL,
  city_id       uuid NOT NULL,             -- денормализовано из warehouse для дешёвой гео-фильтрации
  warehouse_id  uuid NOT NULL,
  price         numeric(12,2) NOT NULL,    -- с наценкой платформы
  stock_qty     integer NOT NULL,
  price_list_id uuid NOT NULL,
  updated_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (supplier_id, product_id, warehouse_id)
);
CREATE INDEX offer_city_product_idx ON pricing.offer (city_id, product_id);
CREATE TABLE pricing.markup_policy (
  id uuid PRIMARY KEY, supplier_id uuid, category_id uuid, markup numeric(6,4) NOT NULL DEFAULT 1.0
);

-- ===== order =====
CREATE SCHEMA "order";
CREATE TABLE "order".orders (
  id            uuid PRIMARY KEY,
  buyer_company_id uuid NOT NULL REFERENCES identity.company(id),
  delivery_city_id uuid NOT NULL REFERENCES geo.city(id),
  supplier_id   uuid NOT NULL REFERENCES partner.supplier(id),  -- 1 заказ = 1 поставщик (ADR-005)
  status        varchar(20) NOT NULL CHECK (status IN
                ('draft','confirmed','in_production','shipped','delivered','closed')),
  total_amount  numeric(12,2) NOT NULL DEFAULT 0,
  created_at    timestamptz NOT NULL DEFAULT now(),
  confirmed_at  timestamptz
);
CREATE TABLE "order".order_item (
  id           uuid PRIMARY KEY,
  order_id     uuid NOT NULL REFERENCES "order".orders(id),
  product_id   uuid NOT NULL,
  qty          integer NOT NULL CHECK (qty > 0),
  price_snapshot numeric(12,2) NOT NULL,   -- цена на момент подтверждения
  stock_snapshot integer NOT NULL,
  warehouse_id uuid NOT NULL REFERENCES geo.warehouse(id)
);

-- ===== fulfillment =====
CREATE SCHEMA fulfillment;
CREATE TABLE fulfillment.shipment (
  id           uuid PRIMARY KEY,
  order_id     uuid NOT NULL REFERENCES "order".orders(id),
  supplier_id  uuid NOT NULL REFERENCES partner.supplier(id),
  carrier_id   uuid REFERENCES partner.carrier(id),  -- NULL => поставщик везёт сам
  method       varchar(16) NOT NULL CHECK (method IN ('supplier_direct','carrier')),
  tracking_no  text,
  status       varchar(20) NOT NULL CHECK (status IN
               ('created','handed_to_carrier','in_transit','delivered')),
  created_at   timestamptz NOT NULL DEFAULT now()
);

-- ===== document =====
CREATE SCHEMA doc;
CREATE TABLE doc.document (
  id          uuid PRIMARY KEY,
  kind        varchar(8) NOT NULL CHECK (kind IN ('invoice','waybill','udp')),
  number      text NOT NULL,
  issued_at   timestamptz NOT NULL DEFAULT now(),
  order_id    uuid NOT NULL REFERENCES "order".orders(id),
  shipment_id uuid REFERENCES fulfillment.shipment(id),
  seller_id   uuid NOT NULL REFERENCES partner.supplier(id),
  buyer_id    uuid NOT NULL REFERENCES identity.company(id),
  status      varchar(12) NOT NULL CHECK (status IN ('draft','issued','sent','confirmed')),
  content_pdf bytea,
  content_xml xml,
  UNIQUE (kind, seller_id, number)
);

-- ===== outbox (межконтекстные события, гарантированная доставка) =====
CREATE TABLE platform.outbox (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  aggregate text NOT NULL, event_type text NOT NULL, payload jsonb NOT NULL,
  published_at timestamptz
);
```

Ключевые индексы чтения: `pricing.offer(city_id, product_id)` — витрина по городу; `order(buyer_company_id, status)`; `price_list(supplier_id, status)`.

---

## 6. REST API + Swagger + хэндлеры (happy path)

Префикс `/api/v1`. Auth: Bearer JWT (claims: company_id, verified=true). Все buyer-endpoints требуют верифицированную компанию (B2B-gate). Контракт — в `api/openapi/marketplace.yaml`.

### Таблица: эндпоинт → handler → command/query → агрегат/read-модель

| # | Метод, путь | HTTP-хэндлер | Команда/Запрос (app/) | Мишень |
|---|---|---|---|---|
| 1 | `POST /auth/login` | `identity.Handler.Login` | cmd `Login` | User/Company |
| 2 | `GET /companies/me` | `identity.Handler.WhoAmI` | qry `GetCurrentCompany` | Company |
| 3 | `GET /cities` | `geo.Handler.ListCities` | qry `ListCoveredCities` | geo.warehouse (покрытие) |
| 4 | `GET /catalog/products?city=&q=&category=&page=` | `catalog.Handler.BrowseProducts` | qry `BrowseOffers` | `pricing.offer` (фильтр city_id) |
| 5 | `GET /catalog/products/{id}?city=` | `catalog.Handler.GetProduct` | qry `GetProductCardWithOffers` | Product + offers |
| 6 | `POST /suppliers` (admin) | `partner.Handler.CreateSupplier` | cmd `RegisterSupplier` | Supplier |
| 7 | `POST /suppliers/{id}/warehouses` (admin) | `geo.Handler.AddWarehouse` | cmd `OpenWarehouse` | Warehouse |
| 8 | `POST /suppliers/{id}/price-lists` (upload) | `integration.Handler.UploadPriceList` | cmd `ImportPriceList` | PriceList(draft) |
| 9 | `POST /price-lists/{id}/publish` | `integration.Handler.PublishPriceList` | cmd `PublishPriceList` | PriceList → outbox `PriceListPublished` → rebuild offers |
| 10 | `POST /orders/draft` | `order.Handler.CreateDraft` | cmd `CreateDraftOrder` | Order(DRAFT) |
| 11 | `POST /orders/{id}/confirm` | `order.Handler.Confirm` | cmd `ConfirmOrder` | Order(DRAFT→CONFIRMED), проверка offer |
| 12 | `GET /orders?status=&page=` | `order.Handler.ListMine` | qry `ListBuyerOrders` | orders |
| 13 | `GET /orders/{id}` | `order.Handler.Get` | qry `GetOrderDetails` | Order view |
| 14 | `POST /supplier/orders/{id}/accept` (поставщик) | `order.Handler.SupplierAccept` | cmd `AcceptOrderBySupplier` | Order(CONFIRMED→IN_PRODUCTION) |
| 15 | `POST /shipments` (из события OrderAccepted) | нет HTTP — `fulfillment.Consumer` | cmd `CreateShipment` | Shipment(CREATED), выбор method |
| 16 | `POST /shipments/{id}/handoff` | `fulfillment.Handler.HandoffToCarrier` | cmd `HandoffToCarrier` | Shipment(+tracking из КИТ) |
| 17 | `POST /shipments/{id}/deliver` | `fulfillment.Handler.MarkDelivered` | cmd `MarkDelivered` | Shipment→DELIVERED, outbox `ShipmentDelivered`→Order shipped/delivered |
| 18 | `GET /shipments/{id}/track` | `fulfillment.Handler.Track` | qry `TrackShipment` | Shipment view |
| 19 | `POST /orders/{id}/documents` | `doc.Handler.IssueDocument` | cmd `IssueDocument` | Document(invoice/waybill/udp) |
| 20 | `GET /orders/{id}/documents` | `doc.Handler.ListDocuments` | qry `ListOrderDocuments` | documents |
| 21 | `GET /documents/{id}/download?type=pdf|xml` | `doc.Handler.Download` | qry `GetDocumentContent` | Document |

### Типовой поток happy path

```
Поставщик загружает прайс (#8) → публикация (#9) → пересборка pricing.offer (outbox)
Покупатель выбирает город (#3) → смотрит товары с ценой/остатком только по своему городу (#4,#5)
→ создаёт draft (#10) → confirm: платформа проверяет offer(stock, city coverage) (#11)
→ поставщик принимает (#14) → событие создаёт shipment (#15): self_delivery или заказ заявки в КИТ (#16)
→ доставка (#17) → документы счёт/УПД (#19) → закрытие заказа.
```

---

## 7. Architectural Decision Records

Кратко, детали в `docs/adr/`:

* **ADR-001 Modular monolith, схемы по контекстам.** Один Go-бинарь, границы — пакеты + PG-схемы + запрет импорта domain другого контекста (enforce: import-boundary lint/depguard). Дёшево сейчас, режем на сервисы по событию роста.
* **ADR-002 Прайс-листы: snapshot-publish, не UPDATE в карточку.** Новый лист публикуется атомарно, старый → superseded. Даёт воспроизводимость («что видел клиент 12.11»), идемпотентность загрузки (checksum), отсутствие частичных обновлений.
* **ADR-003 Гео-фильтрация через денормализованный `offer.city_id`.** Покрытие «склад↔город» материализуется в read-модель витрины; запрос витрины — один индекс, без JOIN на geo в горячем пути.
* **ADR-004 Outbox вместо прямых публикаций в брокер.** Транзакционная запись события вместе с изменением агрегата; relay доставляет в NATS/Kafka. Гарантирует консистентность «прайс опубликован → офферы пересобрали», «заказ принят → shipment создан».
* **ADR-005 Заказ = один поставщик.** Смешанная корзина сплитится на supplier-orders на этапе CreateDraftOrder. Упрощает дропшип-контракты, документы (1 счёт = 1 продавец) и фулфилмент.
* **ADR-006 Snapshot цены/остатка в order_item.** B2B-документы (счёт, УПД) не должны меняться задним числом из-за обновления прайса.

## 8. Риски / следующий шаг

* Matching SKU→Product — узкое место качества каталога; авто-матчинг + ручная очередь (`matched_by`).
* Гонка остатка при confirm — на шапе негативных кейсов: резерв offer (optimistic lock) либо подтверждение наличия у поставщика синхронно.
* Негативные кейсы (шаг 2): прайс с битыми SKU, склад закрыт после показа, отказ поставщика, возврат, рассинхрон КИТ.
* Имплементация (шаг 3): скелет по слоям + golang-migrate + oapi-codegen из swagger-контракта.
