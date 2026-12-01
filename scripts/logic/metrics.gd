class_name Metrics
extends RefCounted
## T66: метрики прохождения в локальном сохранении (в сеть ничего не уходит). Работает над словарём Save.data.

const PURCHASES_MAX: int = 200


## Дополняет поля метрик. true, если что-то изменилось. zone_count это ZoneData.count().
static func migrate(data: Dictionary, zone_count: int) -> bool:
	var changed: bool = false
	if not (data.get("metrics_zone_enter_s") is Array):
		data["metrics_zone_enter_s"] = []
		changed = true
	var arr: Array = data["metrics_zone_enter_s"]
	while arr.size() < zone_count:
		arr.append(-1.0)
		changed = true
	var t: Variant = data.get("metrics_active_s")
	if typeof(t) != TYPE_FLOAT and typeof(t) != TYPE_INT:
		data["metrics_active_s"] = 0.0
		changed = true
	if not (data.get("metrics_purchases") is Array):
		data["metrics_purchases"] = []
		changed = true
	var purchases: Array = data["metrics_purchases"]
	while purchases.size() > PURCHASES_MAX:
		purchases.remove_at(0)
		changed = true
	return changed


## Активное время игры, секунд.
static func add_active(data: Dictionary, delta: float) -> void:
	if is_nan(delta) or delta <= 0.0:
		return
	data["metrics_active_s"] = float(data.get("metrics_active_s", 0.0)) + delta


## Первый вход в биом: пишет активное время, если там -1. true, если записано.
static func mark_zone(data: Dictionary, zone: int, zone_count: int) -> bool:
	if zone < 0:
		return false
	migrate(data, maxi(zone_count, zone + 1))
	var arr: Array = data["metrics_zone_enter_s"]
	if float(arr[zone]) >= 0.0:
		return false
	arr[zone] = float(data.get("metrics_active_s", 0.0))
	return true


## Покупка: запись {id, t}. Больше PURCHASES_MAX записей: старые удаляются.
static func add_purchase(data: Dictionary, id: String) -> void:
	migrate(data, 0)
	var purchases: Array = data["metrics_purchases"]
	purchases.append({"id": id, "t": float(data.get("metrics_active_s", 0.0))})
	while purchases.size() > PURCHASES_MAX:
		purchases.remove_at(0)
