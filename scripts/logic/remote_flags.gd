class_name RemoteFlags
extends RefCounted
## T66: безопасное чтение удалённых флагов. Без узлов и автозагрузок.
## Не число (текст, пусто, null, bool, NaN) даёт значение по умолчанию; число вне диапазона обрезается.
## Строки с числом ("0.3") принимаются: SDK отдаёт флаги строками.


static func number(value: Variant, default_value: float, min_v: float, max_v: float) -> float:
	var f: float = default_value
	match typeof(value):
		TYPE_INT, TYPE_FLOAT:
			f = float(value)
		TYPE_STRING, TYPE_STRING_NAME:
			var s: String = String(value).strip_edges()
			if not s.is_valid_float():
				return default_value
			f = s.to_float()
		_:
			return default_value
	if is_nan(f):
		return default_value
	return clampf(f, min_v, max_v)


## Прибавка буста, секунд: от 0,5x до 2x исходного значения.
static func boost_s(value: Variant, default_s: int) -> int:
	var d: float = float(default_s)
	return int(round(number(value, d, d * 0.5, d * 2.0)))
