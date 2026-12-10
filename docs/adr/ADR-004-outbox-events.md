# ADR-004. Transactional Outbox для межконтекстных событий

**Статус:** принят (шаг 1)

## Контекст
Доменная логика построена на событиях: `PriceListPublished` → пересборка витрины; `OrderAcceptedBySupplier` → создание shipment; `ShipmentDelivered` → статусы заказа и генерация документов. Прямая публикация в брокер из бизнес-транзакции даёт классическую проблему dual write (событие ушло — транзакция откатилась, или наоборот).

## Решение
Событие агрегата пишется в `platform.outbox` в той же транзакции PG, что и изменение агрегата. Relay (goroutine/CronJob) публикует непублшикованные строки в NATS JetStream (at-least-once), consumer'ы идемпотентны (event id / UPSERT по ключу).

Ключевые события happy path:
| Событие | Producer | Consumer(s) | Эффект |
|---|---|---|---|
| PriceListPublished | Catalog | Pricing | rebuild offer по поставщику |
| OrderConfirmed | Order | Integration | уведомление поставщика (API/email) |
| OrderAcceptedBySupplier | Order | Fulfillment | CreateShipment (выбор метода) |
| ShipmentHandedOff | Fulfillment | Order | order → shipped, tracking |
| ShipmentDelivered | Fulfillment | Order, Document | order → delivered; автогенерация УПД |

## Последствия
Гарантированная доставка без распределённых транзакций; таблица outbox чистится архивацией. Цена: задержка релей-цикла (мс–секунды), приёмлемая для всех сценариев кроме confirm заказа (он синхронный, через команду, не событие).
