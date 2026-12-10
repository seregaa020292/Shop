-- 0001_init: схемы контекстов + таблицы (happy path)
CREATE EXTENSION IF NOT EXISTS citext;

CREATE SCHEMA IF NOT EXISTS identity;
CREATE SCHEMA IF NOT EXISTS partner;
CREATE SCHEMA IF NOT EXISTS geo;
CREATE SCHEMA IF NOT EXISTS catalog;
CREATE SCHEMA IF NOT EXISTS pricing;
CREATE SCHEMA IF NOT EXISTS "order";
CREATE SCHEMA IF NOT EXISTS fulfillment;
CREATE SCHEMA IF NOT EXISTS doc;
CREATE SCHEMA IF NOT EXISTS platform;

-- ===== identity =====
CREATE TABLE identity.company (
  id            uuid PRIMARY KEY,
  inn           varchar(12) NOT NULL UNIQUE,
  kpp           varchar(9),
  legal_name    text NOT NULL,
  entity_type   varchar(8) NOT NULL CHECK (entity_type IN ('ooo','ip')),
  status        varchar(16) NOT NULL DEFAULT 'unverified'
                CHECK (status IN ('unverified','verified','blocked')),
  banking_info  jsonb,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE identity."user" (
  id            uuid PRIMARY KEY,
  company_id    uuid NOT NULL REFERENCES identity.company(id),
  email         citext NOT NULL UNIQUE,
  role          varchar(16) NOT NULL CHECK (role IN ('buyer','admin')),
  password_hash text NOT NULL
);

-- ===== partner =====
CREATE TABLE partner.supplier (
  id                uuid PRIMARY KEY,
  name              text NOT NULL,
  contract_number   text,
  fulfillment_mode  varchar(16) NOT NULL
                    CHECK (fulfillment_mode IN ('self_delivery','requires_carrier')),
  integration_kind  varchar(16) NOT NULL CHECK (integration_kind IN ('xml','csv','http_api')),
  integration_cfg   jsonb NOT NULL,
  is_active         boolean NOT NULL DEFAULT true
);

CREATE TABLE partner.carrier (
  id        uuid PRIMARY KEY,
  name      text NOT NULL,
  api_base  text NOT NULL,
  cred_ref  text NOT NULL,
  is_active boolean NOT NULL DEFAULT true
);

-- ===== geo =====
CREATE TABLE geo.city (
  id        uuid PRIMARY KEY,
  fias_code text UNIQUE,
  name      text NOT NULL,
  region    text NOT NULL
);

CREATE TABLE geo.warehouse (
  id          uuid PRIMARY KEY,
  supplier_id uuid NOT NULL REFERENCES partner.supplier(id),
  city_id     uuid NOT NULL REFERENCES geo.city(id),
  address     text NOT NULL,
  is_active   boolean NOT NULL DEFAULT true,
  UNIQUE (supplier_id, city_id)
);

-- ===== catalog =====
CREATE TABLE catalog.category (
  id        uuid PRIMARY KEY,
  parent_id uuid REFERENCES catalog.category(id),
  name      text NOT NULL
);

CREATE TABLE catalog.product (
  id          uuid PRIMARY KEY,
  category_id uuid REFERENCES catalog.category(id),
  name        text NOT NULL,
  brand       text,
  attrs       jsonb NOT NULL DEFAULT '{}',
  unit        varchar(16) NOT NULL DEFAULT 'pcs',
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX product_category_idx ON catalog.product (category_id);

CREATE TABLE catalog.supplier_item (
  id           uuid PRIMARY KEY,
  supplier_id  uuid NOT NULL REFERENCES partner.supplier(id),
  sku_supplier text NOT NULL,
  product_id   uuid NOT NULL REFERENCES catalog.product(id),
  matched_by   varchar(8) NOT NULL CHECK (matched_by IN ('auto','manual')),
  UNIQUE (supplier_id, sku_supplier)
);

CREATE TABLE catalog.price_list (
  id           uuid PRIMARY KEY,
  supplier_id  uuid NOT NULL REFERENCES partner.supplier(id),
  source       varchar(16) NOT NULL CHECK (source IN ('file','feed','api')),
  status       varchar(16) NOT NULL
               CHECK (status IN ('draft','validating','published','superseded','rejected')),
  loaded_at    timestamptz NOT NULL DEFAULT now(),
  published_at timestamptz,
  checksum     text NOT NULL,
  UNIQUE (supplier_id, checksum)
);
CREATE INDEX price_list_supplier_status_idx ON catalog.price_list (supplier_id, status);

CREATE TABLE catalog.price_list_item (
  price_list_id uuid NOT NULL REFERENCES catalog.price_list(id) ON DELETE CASCADE,
  sku_supplier  text NOT NULL,
  price         numeric(12,2) NOT NULL CHECK (price >= 0),
  stock_qty     integer NOT NULL CHECK (stock_qty >= 0),
  warehouse_id  uuid NOT NULL REFERENCES geo.warehouse(id),
  PRIMARY KEY (price_list_id, sku_supplier)
);

-- ===== pricing (read-модель витрины, обновляется consumer'ом outbox) =====
CREATE TABLE pricing.offer (
  supplier_id   uuid NOT NULL,
  product_id    uuid NOT NULL,
  city_id       uuid NOT NULL,
  warehouse_id  uuid NOT NULL,
  price         numeric(12,2) NOT NULL CHECK (price >= 0),
  stock_qty     integer NOT NULL CHECK (stock_qty >= 0),
  price_list_id uuid NOT NULL,
  updated_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (supplier_id, product_id, warehouse_id)
);
CREATE INDEX offer_city_product_idx ON pricing.offer (city_id, product_id);

CREATE TABLE pricing.markup_policy (
  id          uuid PRIMARY KEY,
  supplier_id uuid REFERENCES partner.supplier(id),
  category_id uuid REFERENCES catalog.category(id),
  markup      numeric(6,4) NOT NULL DEFAULT 1.0 CHECK (markup >= 1.0)
);

-- ===== order =====
CREATE TABLE "order".orders (
  id               uuid PRIMARY KEY,
  buyer_company_id uuid NOT NULL REFERENCES identity.company(id),
  delivery_city_id uuid NOT NULL REFERENCES geo.city(id),
  supplier_id      uuid NOT NULL REFERENCES partner.supplier(id),
  status           varchar(20) NOT NULL DEFAULT 'draft'
                   CHECK (status IN ('draft','confirmed','in_production',
                                     'shipped','delivered','closed')),
  total_amount     numeric(12,2) NOT NULL DEFAULT 0,
  created_at       timestamptz NOT NULL DEFAULT now(),
  confirmed_at     timestamptz
);
CREATE INDEX order_buyer_status_idx ON "order".orders (buyer_company_id, status);

CREATE TABLE "order".order_item (
  id             uuid PRIMARY KEY,
  order_id       uuid NOT NULL REFERENCES "order".orders(id),
  product_id     uuid NOT NULL REFERENCES catalog.product(id),
  qty            integer NOT NULL CHECK (qty > 0),
  price_snapshot numeric(12,2) NOT NULL,
  stock_snapshot integer NOT NULL,
  warehouse_id   uuid NOT NULL REFERENCES geo.warehouse(id)
);
CREATE INDEX order_item_order_idx ON "order".order_item (order_id);

-- ===== fulfillment =====
CREATE TABLE fulfillment.shipment (
  id          uuid PRIMARY KEY,
  order_id    uuid NOT NULL REFERENCES "order".orders(id),
  supplier_id uuid NOT NULL REFERENCES partner.supplier(id),
  carrier_id  uuid REFERENCES partner.carrier(id),
  method      varchar(16) NOT NULL CHECK (method IN ('supplier_direct','carrier')),
  tracking_no text,
  status      varchar(20) NOT NULL DEFAULT 'created'
              CHECK (status IN ('created','handed_to_carrier','in_transit','delivered')),
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX shipment_order_idx ON fulfillment.shipment (order_id);

-- ===== document =====
CREATE TABLE doc.document (
  id          uuid PRIMARY KEY,
  kind        varchar(8) NOT NULL CHECK (kind IN ('invoice','waybill','udp')),
  number      text NOT NULL,
  issued_at   timestamptz NOT NULL DEFAULT now(),
  order_id    uuid NOT NULL REFERENCES "order".orders(id),
  shipment_id uuid REFERENCES fulfillment.shipment(id),
  seller_id   uuid NOT NULL REFERENCES partner.supplier(id),
  buyer_id    uuid NOT NULL REFERENCES identity.company(id),
  status      varchar(12) NOT NULL DEFAULT 'draft'
              CHECK (status IN ('draft','issued','sent','confirmed')),
  content_pdf bytea,
  content_xml xml,
  UNIQUE (kind, seller_id, number)
);
CREATE INDEX document_order_idx ON doc.document (order_id);

-- ===== outbox =====
CREATE TABLE platform.outbox (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  occurred_at  timestamptz NOT NULL DEFAULT now(),
  aggregate    text NOT NULL,
  event_type   text NOT NULL,
  payload      jsonb NOT NULL,
  published_at timestamptz
);
CREATE INDEX outbox_unpublished_idx ON platform.outbox (id) WHERE published_at IS NULL;
