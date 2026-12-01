extends Node
## Состояние игры и все операции над ним (контракт R5).
## Данные лежат в Save.data, здесь только логика. Деньги меняются только через add_money и spend.
## Каждое событие (получение, покупка, продажа, размещение) вызывает Save.save_data().
## tick() не сохраняет: автосохранение по таймеру AUTOSAVE_S в _process.

signal money_changed(value: float)
signal strength_changed(value: int)
signal bar_affordable(index: int)   # денег хватает на следующий турник (уведомление)
signal inventory_changed          # список зверей или их размещение изменились
signal lucky_changed              # T58: изменилось число «Счастливых бросков» (куплены или потрачены)
signal luck_state_changed         # обновились счётчики джекпота (шкала «до джекпота»)
signal slots_changed
signal food_changed               # куплена или выбрана еда
signal bar_changed               # куплен турник
signal xp_changed                # опыт силы изменился (шкала тренировки, T14)
signal animal_received(animal: Dictionary, is_new: bool)   # {uid, animal_id, variant, placed}, у сразу проданного ещё sold = 1
signal boost_changed
signal mini_zone_reached(zone: int, index: int, reward: float)   # T46: дальность впервые вошла в новую мини-зону
signal pet_unlocked(zone: int, pet_id: String)   # T53: в Индексе собраны все звери зоны, питомец открылся
signal pet_active_changed(pet_id: String)        # T53: выбран другой питомец (пусто: питомца с игроком нет)
signal notice(key: String, args: Array)      # короткие сообщения игроку
# T38: уведомление о доступной покупке еды
signal food_affordable(tier: int)  # денег достаточно для еды tier
# T23: нужен для показа предупреждения перед межстраничной рекламой (путь Б).
signal backup_ad_warning_needed
# T24b: мультиплеер
signal mp_sessions_loaded(opponents: Array)
signal mp_neighbor_transaction(opponent_id: String, transactions: Array)
signal mp_neighbor_finish(opponent_id: String)

const MONEY_SIGNAL_INTERVAL: float = 0.1     # как часто tick сообщает об изменении денег

var _income_dirty: bool = true
var _base_income: float = 0.0
var _money_signal_t: float = 0.0
var _autosave_t: float = 0.0
var _boost_was_active: bool = false
var _loaded: bool = false   # до Game.start() не тикаем и не сохраняем: Save.data ещё не загружен
var offline_pending: float = 0.0   # T21: сумма накопленного оффлайн-дохода, ожидающая получения
var _focused: bool = true          # T66: окно игры в фокусе (нужно для активного времени метрик)

# T24c: удалённые флаги (Remote Config). Значения по умолчанию из GameConfig.
var remote_ad_interval_s: float = GameConfig.AD_INTERVAL_S
var remote_ad_first_s: float = GameConfig.AD_FIRST_S
var remote_boost_s: int = GameConfig.BOOST_S
var remote_offline_rate: float = GameConfig.OFFLINE_RATE   # T66: флаг offline_rate (0.0-0.5)
var remote_xp_mult: float = 1.0                            # T66: флаг xp_mult (0.5-2.0)
var _zones_open: int = GameConfig.ZONES_OPEN_DEFAULT   # T62: сколько биомов открыто (флаг zones_open)


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT:
		_focused = false
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN:
		_focused = true


func _process(delta: float) -> void:
	if not _loaded:
		# Иначе автосохранение до Save.load_all() затрёт файл дефолтами.
		return
	tick(delta)
	# T66: активное время: окно в фокусе и нет окна оффлайн-дохода. На паузе рекламы _process не вызывается.
	if _focused and offline_pending <= 0.0:
		Metrics.add_active(Save.data, minf(delta, 1.0))
	_autosave_t += delta
	if _autosave_t >= GameConfig.AUTOSAVE_S:
		_autosave_t = 0.0
		_touch_last_seen()
		Save.save_data()


## Вызывается после Save.load_all(). Переносит старые сохранения и записывает время.
func start() -> void:
	_migrate_animals()
	_migrate_variants()
	ZoneProgress.ensure_migrated()
	# T53: питомцы открываются до расчёта оффлайна, иначе бонус дохода не попадёт в накопленное.
	_migrate_pets()
	check_pet_unlocks()
	init_mini_zone()
	await _load_remote_config()
	# T66: метрики. Лес считается пройденным с начала игры.
	Metrics.migrate(Save.data, ZoneData.count())
	Metrics.mark_zone(Save.data, 0, ZoneData.count())
	_loaded = true
	_income_dirty = true
	_calc_offline_income()   # до _touch_last_seen: иначе «время отсутствия» всегда ~0 и окно не появляется
	_touch_last_seen()
	# T23: инициализируем время старта сессии для рекламы.
	var now: int = int(Time.get_unix_time_from_system())
	if Save.data["session_start_time"] == 0:
		Save.data["session_start_time"] = now
		Save.save_data()
	
	# T26: создаём SoundBank как дочерний узел Game.
	const SoundBank := preload("res://scripts/util/sound_bank.gd")
	var sound_bank: Node = SoundBank.new()
	sound_bank.name = "SoundBank"
	add_child(sound_bank)
	# Применяем сохранённое состояние звука
	sound_bank.set_enabled(Save.data.get("sound_on", true))


# T24c: загружает удалённые флаги (Remote Config) через Ya.get_flags().
# Вызывается до _loaded = true, чтобы настройки были доступны сразу.
# T66: числовые флаги проходят через RemoteFlags: мусор даёт значение по умолчанию, число вне диапазона обрезается.
func _load_remote_config() -> void:
	var defaults: Dictionary = {
		"ad_interval_s": GameConfig.AD_INTERVAL_S,
		"ad_first_s": GameConfig.AD_FIRST_S,
		"boost_s": GameConfig.BOOST_S,
		"zones_open": GameConfig.ZONES_OPEN_DEFAULT,
		"offline_rate": GameConfig.OFFLINE_RATE,
		"xp_mult": 1.0,
	}
	var flags: Dictionary = await Ya.get_flags(defaults)
	remote_ad_interval_s = float(flags.get("ad_interval_s", GameConfig.AD_INTERVAL_S))
	remote_ad_first_s = float(flags.get("ad_first_s", GameConfig.AD_FIRST_S))
	remote_boost_s = RemoteFlags.boost_s(flags.get("boost_s", GameConfig.BOOST_S), GameConfig.BOOST_S)
	remote_offline_rate = RemoteFlags.number(flags.get("offline_rate", GameConfig.OFFLINE_RATE), GameConfig.OFFLINE_RATE, 0.0, 0.5)
	remote_xp_mult = RemoteFlags.number(flags.get("xp_mult", 1.0), 1.0, 0.5, 2.0)
	# T62: число открытых биомов; мусор и пустое значение дают 5, диапазон 1…ZoneData.total().
	_zones_open = ZoneData.sanitize_open(flags.get("zones_open", GameConfig.ZONES_OPEN_DEFAULT))
	ZoneData.open_limit = _zones_open


## T62: сколько биомов открыто (1…ZoneData.total()). Берётся из удалённого флага zones_open, по умолчанию 5.
func zones_open() -> int:
	return _zones_open


# T21: считает оффлайн-доход и кладёт в offline_pending, если он больше нуля.
func _calc_offline_income() -> void:
	var now: int = int(Time.get_unix_time_from_system())
	var last: int = _i("last_seen")
	var away_s: float = float(now - last)
	if away_s < float(GameConfig.OFFLINE_MIN_S):
		return
	var income: float = income_per_sec()
	if income <= 0.0:
		return
	var gain: float = Economy.offline_gain(away_s, income, remote_offline_rate)
	if gain > 0.0:
		offline_pending = gain


# ---------- Чтение состояния ----------

func money() -> float:
	return _f("money")


func strength() -> int:
	return _i("strength")


## Накопленный опыт до следующего уровня силы.
func strength_xp() -> float:
	return _f("strength_xp")


## Уровень расширения загона (0-8): нужен ходьбе игрока внутри загона.
func slots_level() -> int:
	return _i("slots_level")


## Индекс лучшего купленного турника (он один стоит в мире), -1 если турников нет.
func best_bar() -> int:
	return bars_owned() - 1


## Сколько турников куплено (0-10). В мире стоит только лучший, он заменяет прежний на том же месте.
func bars_owned() -> int:
	return clampi(_i("bars_owned"), 0, UpgradeData.BARS.size())


## Цена следующего турника, -1 если куплены все.
func next_bar_price() -> float:
	var next: int = bars_owned()
	if next >= UpgradeData.BARS.size():
		return -1.0
	return float(UpgradeData.BARS[next]["price"])


## Последняя купленная еда (индекс 0-14).
func food_unlocked() -> int:
	return _i("food_unlocked")


## Выбранная еда (индекс 0-14).
func food_selected() -> int:
	return _i("food_selected")


func total_slots() -> int:
	return UpgradeData.START_SLOTS + _i("slots_level") * UpgradeData.SLOTS_PER_LEVEL


func placed_count() -> int:
	var n: int = 0
	for a in _animals():
		if int(a["placed"]) == 1:
			n += 1
	return n


## Копии размещённых зверей, порядок стабильный по uid.
func placed_animals() -> Array:
	var result: Array = []
	for a in _animals():
		if int(a["placed"]) == 1:
			result.append((a as Dictionary).duplicate())
	result.sort_custom(func(x: Dictionary, y: Dictionary) -> bool: return int(x["uid"]) < int(y["uid"]))
	return result


## Доход в секунду от размещённых зверей с учётом буста.
func income_per_sec() -> float:
	if _income_dirty:
		_base_income = 0.0
		for a in _animals():
			if int(a["placed"]) == 1:
				_base_income += Economy.income(String(a["animal_id"]), _variant_of(a), _size_of(a))
		_income_dirty = false
	var income: float = _base_income
	# T24a: покупка «доход x2 навсегда» и буст за рекламу перемножаются.
	if _b("cash_x2"):
		income *= float(ShopData.CASH_MULT)
	if _boost_active():
		income *= float(GameConfig.BOOST_MULT)
	# T53: бонус активного питомца (только доход). Оффлайн наследует его через income_per_sec.
	income *= PetLogic.bonus_mult("income")
	return income


## Все ли звери зоны найдены.
func is_zone_complete(zone: int) -> bool:
	var found: Array = _arr("found")
	for a in AnimalData.zone_animals(zone):
		if not found.has(String(a["id"])):
			return false
	return true


## Получена ли награда за полностью собранную зону.
func is_zone_reward_claimed(zone: int) -> bool:
	var claimed: Array = _arr("claimed_zones")
	for c in claimed:
		if int(c) == zone:
			return true
	return false


# ---------- Деньги и время ----------

func add_money(x: float) -> void:
	if is_nan(x) or x <= 0.0:
		return
	Save.data["money"] = _f("money") + x
	money_changed.emit(_f("money"))
	_check_food_affordability()
	Save.save_data()


## false, если не хватает денег (ничего не меняется).
func spend(x: float) -> bool:
	if not _take(x):
		return false
	Save.save_data()
	return true


## Начисляет доход за кадр. Не сохраняет.
func tick(delta: float) -> void:
	var active: bool = _boost_active()
	if active != _boost_was_active:
		_boost_was_active = active
		boost_changed.emit()
	var inc: float = income_per_sec()
	if inc <= 0.0 or delta <= 0.0:
		return
	Save.data["money"] = _f("money") + inc * delta
	_money_signal_t += delta
	if _money_signal_t >= MONEY_SIGNAL_INTERVAL:
		_money_signal_t = 0.0
		money_changed.emit(_f("money"))
	_check_food_affordability()


## T38: проверяет, хватает ли денег на доступную некупленную еду, и эмитит сигнал уведомления.
## Уведомление показывается один раз на каждый тип еды до покупки.
## Уведомляется только о еде из уже достигнутых зон.
func _check_food_affordability() -> void:
	var money: float = _f("money")
	_check_bar_affordability(money)
	var notified: Array = _arr("food_notified")
	for tier in FoodData.count():
		if is_food_owned(tier):
			continue
		if not is_food_available(tier):
			continue
		var price: float = FoodData.price(tier)
		if price <= 0.0:
			continue   # бесплатную еду объявлять незачем
		if money >= price and not notified.has(tier):
			notified.append(tier)
			food_affordable.emit(tier)
			return  # только первое уведомление за проверку


# ---------- Сила ----------

## Уведомление «можно купить следующий турник»: один раз на каждый турник (первый, за $1, не в счёт).
func _check_bar_affordability(money: float) -> void:
	var next: int = bars_owned()
	if next < 1 or next >= UpgradeData.BARS.size():
		return
	if next <= _i("bar_notified"):
		return
	if money >= float(UpgradeData.BARS[next]["price"]):
		Save.data["bar_notified"] = next
		bar_affordable.emit(next)


## Добавляет опыт, повышает силу по Economy.xp_needed, лишнее переносится.
func add_xp(x: float) -> void:
	if is_nan(x) or x <= 0.0:
		return
	_apply_xp(x)
	Save.save_data()


## Повторения на турнике (T14): count повторений турника bar_index дают BARS[i].xp * count опыта,
## счётчик reps растёт. Турник должен быть куплен. Возвращает полученный опыт (0, если нельзя).
## Сохраняет только при повышении силы: повторения идут каждые 0.5 с, их хватит записать автосохранением
## или вызовом save_progress() в конце тренировки.
func train_reps(bar_index: int, count: int = 1) -> float:
	if count <= 0 or bar_index < 0 or bar_index >= bars_owned():
		return 0.0
	var gained: float = float(UpgradeData.BARS[bar_index]["xp"]) * float(count)
	# T24a: покупка «опыт с турников x2 навсегда».
	if _b("train_x2"):
		gained *= float(ShopData.TRAIN_MULT)
	# T53: бонус активного питомца на опыт силы.
	gained *= PetLogic.bonus_mult("xp")
	# T66: удалённый флаг xp_mult (0.5-2.0).
	gained *= remote_xp_mult
	Save.data["reps"] = _i("reps") + count
	if _apply_xp(gained):
		Save.save_data()
	return gained


## Записать прогресс сейчас (конец тренировки).
func save_progress() -> void:
	Save.save_data()


# Начисляет опыт без сохранения. true, если сила выросла.
func _apply_xp(x: float) -> bool:
	var xp: float = _f("strength_xp") + x
	var s: int = _i("strength")
	var leveled: bool = false
	var guard: int = 0
	while guard < 10000:
		var need: float = Economy.xp_needed(s)
		if xp < need:
			break
		xp -= need
		s += 1
		leveled = true
		guard += 1
	Save.data["strength_xp"] = xp
	Save.data["strength"] = s
	if leveled:
		strength_changed.emit(s)
	xp_changed.emit()
	return leveled


## T46: старое сохранение (поле -1): мини-зона, достигнутая рекордным броском, запоминается без награды.
func init_mini_zone() -> void:
	if int(Save.data.get("mini_reached", -1)) >= 0:
		return
	Save.data["mini_reached"] = MiniZoneData.global_index(float(_i("best_throw")))
	Save.save_data()


## Гарантия редкого зверя при входе в мини-зону: в старом сохранении уже пройденные мини-зоны не дают её.
func _init_rare_mini() -> void:
	if int(Save.data.get("rare_mini", -1)) < 0:
		Save.data["rare_mini"] = maxi(int(Save.data.get("mini_reached", 0)), 0)



## Бросок выбора зверя со страховкой, джекпотом и гарантией входа в мини-зону. Обновляет и сохраняет счётчики.
## Результат как у SpawnRoller.roll, плюс «jackpot».
func roll_catch(dist: float, food_tier: int, rng: RandomNumberGenerator, luck_mult: float = 1.0) -> Dictionary:
	_init_rare_mini()
	# T53: бонус удачи активного питомца — один общий множитель, как у «Идеально!».
	luck_mult *= PetLogic.bonus_mult("luck")
	var st: Dictionary = {}
	for key in ["pity_mid", "pity_high", "jackpot_count", "jackpot_at", "rare_mini"]:
		st[key] = int(Save.data.get(key, 0))
	LuckPity.ensure(st, rng)
	var mini: int = MiniZoneData.global_index(dist)
	var jackpot: bool = LuckPity.is_jackpot(st, mini)
	# T58: «Счастливый бросок» тратится на этом броске, если они есть (шансы мутаций x2). Находка зверя здесь всегда есть.
	var lucky: bool = ShopLogic.has_lucky(Save.data)
	var res: Dictionary = SpawnRoller.roll(dist, food_tier, _arr("catch_history"), rng, luck_mult,
		{"state": st, "jackpot": jackpot, "found": _arr("found")}, lucky)
	LuckPity.after_roll(st, int(res.get("rank", 1)), jackpot, mini, rng)
	if lucky:
		ShopLogic.consume_lucky(Save.data)
	for key in st:
		Save.data[key] = st[key]
	Save.save_data()
	luck_state_changed.emit()
	if lucky:
		lucky_changed.emit()
	return res


## Для шкалы «до удачи»: {count, target, ready} (ready это следующий бросок джекпот).
func jackpot_progress() -> Dictionary:
	var target: int = maxi(_i("jackpot_at"), 1)
	var count: int = _i("jackpot_count")
	return {"count": count, "target": target, "ready": count + 1 >= target}


## T46: вызывается каждый кадр полёта еды с текущей дальностью (метры от линии). Когда еда физически залетает
## в мини-зону дальше всех прежних, игрок получает награду и сигнал `mini_zone_reached`. Несколько мини-зон
## за один кадр дают одну награду. Мини-зоны, которые игрок только мог бы достать силой, не считаются.
@warning_ignore("integer_division")
func report_flight_distance(dist: float) -> void:
	var g: int = MiniZoneData.global_index(dist)
	var reached: int = int(Save.data.get("mini_reached", -1))
	if reached < 0:
		init_mini_zone()
		reached = int(Save.data.get("mini_reached", 0))
	if g <= reached:
		return
	var zone: int = g / MiniZoneData.PER_ZONE
	var index: int = g % MiniZoneData.PER_ZONE
	var reward: float = MiniZoneData.entry_reward(income_per_sec(), zone)
	# T66: первый вход в биом (залёт еды). Все биомы, которые еда пролетела впервые, получают отметку времени.
	for z in range(maxi(reached, 0) / MiniZoneData.PER_ZONE + 1, zone + 1):
		Metrics.mark_zone(Save.data, z, ZoneData.count())
	Save.data["mini_reached"] = g
	add_money(reward)
	mini_zone_reached.emit(zone, index, reward)


# ---------- Звери ----------

## Новый зверь (variant: 0 обычный, 1-5 мутации; size: ступень размера 0-10):
## ставится в слот, если есть место, иначе в инвентарь.
## При переполнении инвентаря продаётся самый дешёвый неразмещённый (или новый, если он дешевле).
func add_animal(animal_id: String, variant: int, size: int = 0) -> Dictionary:
	var animals: Array = _animals()
	var uid: int = _i("next_uid")
	Save.data["next_uid"] = uid + 1
	var animal: Dictionary = {
		"uid": uid,
		"animal_id": animal_id,
		"variant": VariantData.clamp_variant(variant),
		"size": SizeData.clamp_size(size),
		"placed": 0,
		"pos": [],
	}

	var found: Array = _arr("found")
	var is_new: bool = not found.has(animal_id)
	if is_new:
		found.append(animal_id)
	_touch_catch_history(animal_id)

	if placed_count() < total_slots():
		animal["placed"] = 1
		animal["pos"] = _next_free_position()

	var sold_new: bool = false
	var sold_money: float = 0.0
	var full: bool = animals.size() >= GameConfig.INV_LIMIT
	if full:
		var cheapest: int = _cheapest_unplaced_index()
		var new_price: float = Economy.sell_price(animal_id, int(animal["variant"]), int(animal["size"]))
		if int(animal["placed"]) == 0:
			var cheapest_price: float = INF
			if cheapest != -1:
				cheapest_price = _price_of(animals[cheapest] as Dictionary)
			if cheapest == -1 or new_price <= cheapest_price:
				sold_new = true
				sold_money = new_price
			else:
				sold_money = cheapest_price
				animals.remove_at(cheapest)
				animals.append(animal)
		elif cheapest != -1:
			sold_money = _price_of(animals[cheapest] as Dictionary)
			animals.remove_at(cheapest)
			animals.append(animal)
		else:
			# Недостижимо при лимите 60 и максимуме 20 слотов, но на всякий случай.
			sold_new = true
			sold_money = new_price
			animal["placed"] = 0
	else:
		animals.append(animal)

	if sold_money > 0.0:
		Save.data["money"] = _f("money") + sold_money
		money_changed.emit(_f("money"))
		_check_food_affordability()

	_income_dirty = true
	inventory_changed.emit()
	var result: Dictionary = animal.duplicate()
	if sold_new:
		result["sold"] = 1
	animal_received.emit(result, is_new)
	# T53: последний зверь зоны открывает питомца (сигнал уходит до сохранения, плашка не блокирует игру).
	check_pet_unlocks()
	if full:
		notice.emit("notice_inventory_full", [])
	Save.save_data()
	return result


## Ставит зверя в слот. false, если свободных слотов нет или зверя нет.
func place(uid: int, position: Vector3 = Vector3.INF) -> bool:
	var i: int = _index_of(uid)
	if i == -1:
		return false
	var a: Dictionary = _animals()[i]
	if int(a["placed"]) == 1:
		if position != Vector3.INF:
			return move_placed(uid, position)
		return true
	if placed_count() >= total_slots():
		return false
	a["placed"] = 1
	var p: Vector3 = WorldLayout.clamp_pen_position(position, _i("slots_level")) if position != Vector3.INF else Vector3.ZERO
	if position == Vector3.INF:
		var fallback: Array = _next_free_position()
		p = Vector3(float(fallback[0]), 0.0, float(fallback[1]))
	a["pos"] = [p.x, p.z]
	_income_dirty = true
	inventory_changed.emit()
	Save.save_data()
	return true


func move_placed(uid: int, position: Vector3) -> bool:
	var i: int = _index_of(uid)
	if i == -1:
		return false
	var a: Dictionary = _animals()[i]
	if int(a.get("placed", 0)) != 1:
		return false
	var p: Vector3 = WorldLayout.clamp_pen_position(position, _i("slots_level"))
	a["pos"] = [p.x, p.z]
	inventory_changed.emit()
	Save.save_data()
	return true


func animal_by_uid(uid: int) -> Dictionary:
	var i: int = _index_of(uid)
	return {} if i == -1 else (_animals()[i] as Dictionary).duplicate(true)


## Копии всех зверей (размещённых и в рюкзаке) в порядке получения.
func all_animals() -> Array:
	var result: Array = []
	for a in _animals():
		result.append((a as Dictionary).duplicate(true))
	return result


func backpack_animals() -> Array:
	var result: Array = []
	for a in _animals():
		if int(a.get("placed", 0)) == 0:
			result.append((a as Dictionary).duplicate(true))
	result.sort_custom(func(x: Dictionary, y: Dictionary) -> bool: return int(x["uid"]) < int(y["uid"]))
	return result


func _next_free_position() -> Array:
	var rect: Rect2 = WorldLayout.pen_rect_for_level(_i("slots_level"), 1.5)
	for attempt in 48:
		var candidate := Vector2(randf_range(rect.position.x, rect.end.x), randf_range(rect.position.y, rect.end.y))
		var clear := true
		for a in _animals():
			if int(a.get("placed", 0)) != 1:
				continue
			var saved: Array = a.get("pos", [])
			if saved.size() >= 2 and candidate.distance_to(Vector2(float(saved[0]), float(saved[1]))) < 2.0:
				clear = false
				break
		if clear:
			return [candidate.x, candidate.y]
	var center := rect.get_center()
	return [center.x, center.y]


func unplace(uid: int) -> void:
	var i: int = _index_of(uid)
	if i == -1:
		return
	var a: Dictionary = _animals()[i]
	if int(a["placed"]) == 0:
		return
	a["placed"] = 0
	_income_dirty = true
	inventory_changed.emit()
	Save.save_data()


## Продаёт зверя, возвращает полученную сумму (0, если зверя нет).
func sell(uid: int) -> float:
	var i: int = _index_of(uid)
	if i == -1:
		return 0.0
	var animals: Array = _animals()
	var price: float = _price_of(animals[i] as Dictionary)
	animals.remove_at(i)
	Save.data["money"] = _f("money") + price
	_income_dirty = true
	money_changed.emit(_f("money"))
	_check_food_affordability()
	inventory_changed.emit()
	Save.save_data()
	return price


## Ставит в слоты лучших по доходу, остальных снимает.
## Новому размещённому зверю даёт точку в загоне (иначе у него не было бы сохранённых координат).
func equip_best() -> void:
	var list: Array = _animals().duplicate()   # копия массива, словари те же
	list.sort_custom(func(x: Dictionary, y: Dictionary) -> bool:
		var ix: float = Economy.income(String(x["animal_id"]), _variant_of(x), _size_of(x))
		var iy: float = Economy.income(String(y["animal_id"]), _variant_of(y), _size_of(y))
		if ix != iy:
			return ix > iy
		return int(x["uid"]) < int(y["uid"]))
	var slots: int = total_slots()
	var changed: bool = false
	for i in list.size():
		var want: int = 1 if i < slots else 0
		var a: Dictionary = list[i]
		if int(a["placed"]) != want:
			a["placed"] = want
			changed = true
		if want == 1 and not _valid_saved_pos(a.get("pos", [])):
			a["pos"] = _next_free_position()
			changed = true
	if changed:
		_income_dirty = true
		inventory_changed.emit()
		Save.save_data()


## Продаёт всех неразмещённых ранга 1-4 без мутаций и размера, возвращает сумму.
func sell_extras() -> float:
	var animals: Array = _animals()
	var total: float = 0.0
	var i: int = animals.size() - 1
	while i >= 0:
		var a: Dictionary = animals[i]
		if _is_extra(a):
			total += _price_of(a)
			animals.remove_at(i)
		i -= 1
	if total > 0.0:
		Save.data["money"] = _f("money") + total
		_income_dirty = true
		money_changed.emit(_f("money"))
		_check_food_affordability()
		inventory_changed.emit()
		Save.save_data()
	return total


## Сколько принесёт sell_extras (без продажи), для подписи кнопки.
func extras_value() -> float:
	var total: float = 0.0
	for a in _animals():
		if _is_extra(a):
			total += _price_of(a)
	return total


## Редкий зверь: ранг 7-8, любая мутация или размер 2 и выше. Для подтверждения массовой продажи.
func is_rare_animal(a: Dictionary) -> bool:
	return AnimalData.rank_of(String(a.get("animal_id", ""))) >= GameConfig.RARE_RANK_MIN \
			or _variant_of(a) != VariantData.NONE or _size_of(a) >= GameConfig.RARE_SIZE_MIN


## Есть ли среди неразмещённых редкие.
func backpack_has_rare() -> bool:
	for a in _animals():
		if int(a.get("placed", 0)) == 0 and is_rare_animal(a):
			return true
	return false


## Сколько принесёт продажа всего рюкзака (неразмещённых), без продажи.
func backpack_value() -> float:
	var total: float = 0.0
	for a in _animals():
		if int(a.get("placed", 0)) == 0:
			total += _price_of(a)
	return total


## Продаёт всех неразмещённых зверей (загон не трогает), возвращает сумму.
func sell_backpack() -> float:
	var animals: Array = _animals()
	var total: float = 0.0
	var i: int = animals.size() - 1
	while i >= 0:
		var a: Dictionary = animals[i]
		if int(a.get("placed", 0)) == 0:
			total += _price_of(a)
			animals.remove_at(i)
		i -= 1
	if total > 0.0:
		Save.data["money"] = _f("money") + total
		money_changed.emit(_f("money"))
		_check_food_affordability()
		inventory_changed.emit()
		Save.save_data()
	return total


# ---------- Покупки ----------

## Проверяет, доступна ли еда для покупки (зона достигнута фактическим броском).
## Зона 0 (Лес) всегда доступна. Остальные зоны доступны, если игрок реально долетал до них.
func is_food_available(tier: int) -> bool:
	if tier < 0 or tier >= FoodData.count():
		return false
	var zone: int = FoodData.zone_of(tier)
	if zone >= ZoneData.count():
		return false   # T62: еда закрытого биома не продаётся
	return ZoneProgress.has_reached_zone(zone)

## T38: проверяет, куплена ли еда.
func is_food_owned(tier: int) -> bool:
	if tier < 0 or tier >= FoodData.count():
		return false
	var owned: Array = _arr("food_owned")
	return owned.has(tier)

## T38: максимальная зона, достижимая текущей силой (0-4).
func _get_max_reachable_zone() -> int:
	var dist: float = GameConfig.DIST_K * float(_i("strength"))
	return ZoneData.zone_at(dist)

## T38: проверяет, можно ли купить еду (доступна, не куплена, хватает денег).
func can_buy_food(tier: int) -> bool:
	if not is_food_available(tier):
		return false
	if is_food_owned(tier):
		return false
	var price: float = FoodData.price(tier)
	return _f("money") >= price

## Покупает еду тира tier, если она доступна и хватает денег. Порядок покупки свободный.
func buy_food(tier: int) -> bool:
	if not can_buy_food(tier):
		return false
	if not _take(float(FoodData.FOODS[tier]["price"])):
		return false
	var owned: Array = _arr("food_owned")
	if not owned.has(tier):
		owned.append(tier)
		owned.sort()
	Save.data["food_selected"] = tier   # купленная еда сразу берётся в руки
	var current_max: int = _i("food_unlocked")
	if tier > current_max:
		Save.data["food_unlocked"] = tier
	Metrics.add_purchase(Save.data, "food_%d" % tier)   # T66
	food_changed.emit()
	Save.save_data()
	return true


## Регистрирует фактическое достижение зоны при приземлении еды.
## Вызывается из ThrowController._land().
## Возвращает true, если прогресс зон изменился (открылась новая зона).
func record_zone_reached(zone: int) -> bool:
	var changed: bool = ZoneProgress.record_reached_zone(zone)
	if changed:
		food_changed.emit()
		_check_food_affordability()
	return changed


## Выбирает купленную еду (влияет на шанс редкости).
func select_food(tier: int) -> void:
	if tier < 0 or tier >= FoodData.count():
		return
	if not is_food_owned(tier):
		return
	if tier == _i("food_selected"):
		return
	Save.data["food_selected"] = tier
	food_changed.emit()
	Save.save_data()


## Покупает следующий турник по порядку (места 0-9). Первый стоит $1 (BARS[0]), на старте турников нет.
func buy_bar() -> bool:
	var next: int = bars_owned()
	if next >= UpgradeData.BARS.size():
		return false
	if not _take(float(UpgradeData.BARS[next]["price"])):
		return false
	Save.data["bars_owned"] = next + 1
	Metrics.add_purchase(Save.data, "bar_%d" % next)   # T66
	bar_changed.emit()
	Save.save_data()
	return true


## Покупает следующее расширение участка.
func buy_slots() -> bool:
	var level: int = _i("slots_level")
	# T16: фактический максимум загона — 16 мест, даже если в таблице цен есть будущие уровни.
	if total_slots() + UpgradeData.SLOTS_PER_LEVEL > WorldLayout.SLOT_COUNT:
		return false
	if level >= UpgradeData.SLOT_PRICES.size():
		return false
	if not _take(UpgradeData.SLOT_PRICES[level]):
		return false
	Save.data["slots_level"] = level + 1
	Metrics.add_purchase(Save.data, "slot_%d" % (level + 1))   # T66
	slots_changed.emit()
	Save.save_data()
	return true


## Награда за полностью собранную зону (один раз). 0, если зона не собрана или награда получена.
func claim_zone_reward(zone: int) -> float:
	if zone < 0 or zone >= ZoneData.count():
		return 0.0
	var claimed: Array = _arr("claimed_zones")
	for c in claimed:
		if int(c) == zone:
			return 0.0
	if not is_zone_complete(zone):
		return 0.0
	var reward: float = Economy.zone_reward(zone)
	claimed.append(zone)
	Save.data["money"] = _f("money") + reward
	money_changed.emit(_f("money"))
	_check_food_affordability()
	Save.save_data()
	return reward


## T53: открывает питомцев, чьи зоны полностью собраны. Вызывается при старте и после получения зверя.
## Питомец остаётся открытым навсегда, повторно сигнал не уходит.
func check_pet_unlocks() -> void:
	var changed: bool = false
	var unlocked: Array = _arr("pets_unlocked")
	for pet in PetData.PET_ZONES:
		var id: String = String(pet["id"])
		if unlocked.has(id):
			continue
		if not is_zone_complete(int(pet["zone"])):
			continue
		unlocked.append(id)
		changed = true
		pet_unlocked.emit(int(pet["zone"]), id)
	if changed:
		Save.save_data()


## T53: открыт ли питомец зоны (условие Индекса или запись в сохранении).
func is_pet_unlocked(zone: int) -> bool:
	return PetLogic.is_unlocked(zone)


## T53: выбирает питомца, который ходит с игроком. Пустая строка снимает питомца.
## false, если такого питомца нет или он ещё не открыт. Активен всегда ровно один.
func set_active_pet(pet_id: String) -> bool:
	if pet_id != "":
		var pet: Dictionary = PetData.by_id(pet_id)
		if pet.is_empty() or not is_pet_unlocked(int(pet["zone"])):
			return false
	if String(Save.data.get("pet_active", "")) == pet_id:
		return true
	Save.data["pet_active"] = pet_id
	pet_active_changed.emit(pet_id)
	Save.save_data()
	return true


## T53: id активного питомца (пусто, если с игроком никого).
func active_pet_id() -> String:
	return PetLogic.active_id()


## T21: получает накопленный оффлайн-доход с множителем mult (1 или 2).
## Если offline_pending > 0, начисляет деньги, обнуляет pending и сохраняет.
func claim_offline(mult: float = 1.0) -> float:
	if offline_pending <= 0.0:
		return 0.0
	var gain: float = offline_pending * mult
	Save.data["money"] = _f("money") + gain
	money_changed.emit(_f("money"))
	_check_food_affordability()
	offline_pending = 0.0
	Save.save_data()
	return gain


## T24a: выдаёт купленный за яны товар (id из R9) и сохраняет. `token` — токен покупки: его запоминаем,
## чтобы расходуемая покупка, которую не успели закрыть, не начислилась второй раз.
## Возвращает результат ShopLogic.grant: {known, changed, money, food, bar, lucky}.
func grant_purchase(product_id: String, token: String = "") -> Dictionary:
	var result: Dictionary = ShopLogic.grant(Save.data, product_id, income_per_sec())
	if not bool(result["known"]):
		return result
	ShopLogic.remember_token(Save.data, token)
	if bool(result["changed"]):
		if float(result["money"]) > 0.0:
			money_changed.emit(_f("money"))
			_check_food_affordability()
		if bool(result["food"]):
			food_changed.emit()
		if bool(result["bar"]):
			bar_changed.emit()
		if int(result.get("lucky", 0)) > 0:
			lucky_changed.emit()
		_income_dirty = true
		Save.save_data()
	elif token != "":
		Save.save_data()
	return result


## T24a, T58: сколько «Счастливых бросков» осталось. Каждый бросок с находкой тратит один (roll_catch), шансы мутаций на нём x2.
func lucky_throws() -> int:
	return _i("lucky_throws")


## T22: активирует буст x2 на BOOST_S секунд.
## boost_until = max(now, boost_until) + BOOST_S, но не больше now + BOOST_MAX_S.
## Эмитит boost_changed для обновления UI.
func activate_boost() -> void:
	var now: int = int(Time.get_unix_time_from_system())
	var current_until: int = _i("boost_until")
	var new_until: int = maxi(now, current_until) + remote_boost_s
	var max_allowed: int = now + GameConfig.BOOST_MAX_S
	if new_until > max_allowed:
		new_until = max_allowed
	Save.data["boost_until"] = new_until
	# T23: запоминаем время rewarded для правил рекламы.
	Save.data["last_rewarded_time"] = now
	boost_changed.emit()
	Save.save_data()


# ---------- Внутреннее ----------

# Списывает деньги и сообщает об изменении, но не сохраняет (сохраняет вызывающий).
func _take(x: float) -> bool:
	if is_nan(x) or x < 0.0 or _f("money") < x:
		return false
	if x > 0.0:
		Save.data["money"] = _f("money") - x
		money_changed.emit(_f("money"))
	return true


func _boost_active() -> bool:
	return Time.get_unix_time_from_system() < float(_i("boost_until"))


## T22: возвращает оставшееся время буста в секундах (0, если неактивно).
func boost_remaining() -> int:
	var now: int = int(Time.get_unix_time_from_system())
	var until: int = _i("boost_until")
	var rem: int = until - now
	return maxi(rem, 0)


func _touch_last_seen() -> void:
	Save.data["last_seen"] = int(Time.get_unix_time_from_system())


func _i(key: String) -> int:
	return int(Save.data.get(key, 0))


func _f(key: String) -> float:
	return float(Save.data.get(key, 0.0))


# Массив из сохранения (создаётся, если поля нет). Ссылку не хранить: Save может заменить data.
func _arr(key: String) -> Array:
	if not Save.data.has(key) or not (Save.data[key] is Array):
		Save.data[key] = []
	return Save.data[key]


func _animals() -> Array:
	return _arr("animals")


# Вариант зверя из словаря; у старой записи без поля это обычный (или золото, если ещё есть gold).
func _variant_of(a: Dictionary) -> int:
	if a.has("variant"):
		return VariantData.clamp_variant(int(a["variant"]))
	return 1 if int(a.get("gold", 0)) != 0 else 0


# Ступень размера из словаря; у старой записи без поля это 0.
func _size_of(a: Dictionary) -> int:
	return SizeData.clamp_size(int(a.get("size", 0)))


# Два последних пойманных id, последний в конце массива (для анти-повтора SpawnRoller).
func _touch_catch_history(animal_id: String) -> void:
	var history: Array = _arr("catch_history")
	history.append(animal_id)
	while history.size() > 2:
		history.pop_front()


# Однократный перенос сохранения T11: у зверя появляется size, неизвестный id заменяется зверем той же зоны и ранга.
func _migrate_animals() -> void:
	var changed: bool = false
	for a in _animals():
		var animal: Dictionary = a
		if not animal.has("size"):
			animal["size"] = 0
			changed = true
		else:
			var size: int = SizeData.clamp_size(int(animal["size"]))
			if size != int(animal["size"]):
				animal["size"] = size
				changed = true
		if int(animal.get("placed", 0)) == 1 and not _valid_saved_pos(animal.get("pos", [])):
			animal["pos"] = _next_free_position()
			changed = true
		var id: String = String(animal.get("animal_id", ""))
		if AnimalData.by_id(id).is_empty():
			var replacement: String = AnimalData.legacy_replacement(animal)
			if replacement != "":
				animal["animal_id"] = replacement
				changed = true
	if changed:
		Save.save_data()


# Однократный перенос: поле gold (0/1) становится variant (0/1), gold удаляется. Повторный вызов ничего не меняет.
func _migrate_variants() -> void:
	var changed: bool = false
	for a in _animals():
		var animal: Dictionary = a
		if animal.has("gold"):
			if not animal.has("variant"):
				animal["variant"] = 1 if int(animal["gold"]) != 0 else 0
			animal.erase("gold")
			changed = true
		elif not animal.has("variant"):
			animal["variant"] = 0
			changed = true
		else:
			animal["variant"] = VariantData.clamp_variant(int(animal["variant"]))
	if changed:
		Save.save_data()


# T53: старые сохранения без полей питомцев получают пустые значения, неизвестные id удаляются.
func _migrate_pets() -> void:
	var changed: bool = false
	var unlocked: Array = _arr("pets_unlocked")
	var clean: Array = []
	for raw in unlocked:
		var id: String = String(raw)
		if PetData.by_id(id).is_empty() or clean.has(id):
			changed = true
			continue
		clean.append(id)
	if changed:
		Save.data["pets_unlocked"] = clean
	var active: String = String(Save.data.get("pet_active", ""))
	if active != "" and PetData.by_id(active).is_empty():
		Save.data["pet_active"] = ""
		changed = true
	if changed:
		Save.save_data()


func _valid_saved_pos(value: Variant) -> bool:
	if not value is Array or value.size() < 2:
		return false
	var r: Rect2 = WorldLayout.pen_rect_for_level(_i("slots_level"), 1.5)
	return r.has_point(Vector2(float(value[0]), float(value[1])))


func _index_of(uid: int) -> int:
	var animals: Array = _animals()
	for i in animals.size():
		if int(animals[i]["uid"]) == uid:
			return i
	return -1


func _price_of(a: Dictionary) -> float:
	return Economy.sell_price(String(a["animal_id"]), _variant_of(a), _size_of(a))


# «Лишний»: не размещён, ранг не выше SELL_EXTRAS_MAX_RANK, без мутации и без размера.
func _is_extra(a: Dictionary) -> bool:
	return int(a.get("placed", 0)) == 0 \
			and AnimalData.rank_of(String(a["animal_id"])) <= GameConfig.SELL_EXTRAS_MAX_RANK \
			and _variant_of(a) == VariantData.NONE and _size_of(a) == 0


# Индекс самого дешёвого неразмещённого зверя или -1.
func _cheapest_unplaced_index() -> int:
	var animals: Array = _animals()
	var best: int = -1
	var best_price: float = INF
	for i in animals.size():
		var a: Dictionary = animals[i]
		if int(a["placed"]) == 0:
			var p: float = _price_of(a)
			if p < best_price:
				best_price = p
				best = i
	return best


# ============ T23: Политика межстраничной рекламы ============

## Проверяет, можно ли показать межстраничную рекламу прямо сейчас (путь А или Б).
## Условия R7 редакция 3: прошло AD_FIRST_S от старта сессии, прошло AD_INTERVAL_S от прошлой рекламы,
## прошло AD_AFTER_REWARDED_S от rewarded, нет покупки no_ads, не в запрещённых состояниях.
func can_show_interstitial() -> bool:
	if not _loaded:
		return false
	# Купившим no_ads межстраничной рекламы нет.
	if _b("no_ads"):
		return false
	var now: int = int(Time.get_unix_time_from_system())
	var session_start: int = _i("session_start_time")
	var last_interstitial: int = _i("last_interstitial_time")
	var last_rewarded: int = _i("last_rewarded_time")
	# С начала сессии прошло не меньше AD_FIRST_S.
	if now - session_start < remote_ad_first_s:
		return false
	# С прошлой межстраничной рекламы прошло не меньше AD_INTERVAL_S.
	if now - last_interstitial < remote_ad_interval_s:
		return false
	# После rewarded прошло не меньше AD_AFTER_REWARDED_S.
	if now - last_rewarded < GameConfig.AD_AFTER_REWARDED_S:
		return false
	return true


## Фиксирует время показа межстраничной рекламы.
func record_interstitial_shown() -> void:
	if not _loaded:
		return
	var now: int = int(Time.get_unix_time_from_system())
	Save.data["last_interstitial_time"] = now
	Save.save_data()


## Возвращает true, если игрок в состоянии, допускающем путь Б (FREE или на турнике, без открытых окон).
## Проверяется извне через ThrowController и BarController.
func is_state_allowed_for_backup_ad(throw_controller: ThrowController = null, bar_controller: Node = null) -> bool:
	if throw_controller != null:
		# Не в AIMING, THROWING, FLIGHT, REVEAL.
		var state: String = throw_controller.state
		if state in [ThrowController.STATE_AIMING, ThrowController.STATE_THROWING, ThrowController.STATE_FLIGHT, ThrowController.STATE_REVEAL]:
			return false
	# На турнике проверяется отдельно через BarController (там своё состояние).
	# Окна проверяются через InputRouter.enabled == false (когда окно открыто, роутер отключён).
	return true


# Внутренний хелпер для bool полей.
func _b(key: String) -> bool:
	return bool(Save.data.get(key, false))

# ============ T24: Лидерборд «Лучший бросок» ============

var _leaderboard_timer: float = 0.0
var _leaderboard_pending: int = 0

## Вызывать при новом рекорде броска. Накапливает значение и отправляет не чаще раза в 5 секунд.
func submit_best_throw(score: int) -> void:
	if not _loaded:
		return
	if score <= 0:
		return
	# Накапливаем лучшее значение для отправки.
	if score > _leaderboard_pending:
		_leaderboard_pending = score
	# Если таймер не запущен, отправляем сразу и стартуем таймер.
	if _leaderboard_timer <= 0.0:
		_flush_leaderboard()
		_leaderboard_timer = 5.0

## Внутренний таймер: вызывать каждый кадр из main.gd.
func _tick_leaderboard(delta: float) -> void:
	if _leaderboard_timer > 0.0:
		_leaderboard_timer -= delta
		if _leaderboard_timer <= 0.0 and _leaderboard_pending > 0:
			_flush_leaderboard()

func _flush_leaderboard() -> void:
	if _leaderboard_pending > 0:
		Ya.submit_score("best_throw", _leaderboard_pending)
		_leaderboard_pending = 0


# ============ T23: Путь Б — резервная межстраничная реклама ============

var _backup_ad_timer: float = 0.0
var _backup_ad_pending: bool = false


## Вызывать каждый кадр из main.gd для обновления таймеров рекламы.
func update_ad_timers(delta: float) -> void:
	if not _loaded:
		return
	# Накапливаем время с последнего reveal_completed (когда путь А мог сработать).
	_backup_ad_timer += delta
	if _backup_ad_timer >= GameConfig.AD_BACKUP_S:
		_backup_ad_pending = true


## Сбрасывает таймер пути Б (вызывать когда путь А сработал или khi реклама показана).
func reset_backup_ad_timer() -> void:
	_backup_ad_timer = 0.0
	_backup_ad_pending = false


## Проверяет, нужно ли запустить путь Б, и запускает предупреждение.
## throw_controller: для проверки состояния броска (должен быть FREE).
## bar_controller: для проверки, что игрок на турнике (BarController.is_training()).
## windows_open: true, если какое-то окно открыто (InputRouter.enabled == false).
## Возвращает true, если путь Б запущен (предупреждение показано).
func check_backup_ad(throw_controller: ThrowController, bar_controller: Node, windows_open: bool) -> bool:
	if not _loaded:
		return false
	# T24a: купившим no_ads нет и предупреждений о рекламе (R9).
	if _b("no_ads"):
		return false
	if not _backup_ad_pending:
		return false
	if windows_open:
		return false
	# Состояние броска должно быть FREE.
	var throw_state: String = ThrowController.STATE_FREE
	if throw_controller != null:
		throw_state = throw_controller.state
		if throw_state != ThrowController.STATE_FREE:
			return false
	# На турнике: BarController.is_training() должно быть true.
	# Если не на турнике и не в FREE — не показываем.
	# Но по условию: "FREE или на турнике".
	var on_bar: bool = false
	if bar_controller != null and bar_controller.has_method("is_training"):
		on_bar = bar_controller.is_training()
	if throw_state != ThrowController.STATE_FREE and not on_bar:
		return false
	# Все условия соблюдены, показываем предупреждение.
	_backup_ad_pending = false
	_backup_ad_timer = 0.0
	_show_backup_ad_warning()
	return true


func _show_backup_ad_warning() -> void:
	# Эмитим сигнал, который main.gd слушает.
	backup_ad_warning_needed.emit()


# ============ T24b: Асинхронный мультиплеер (Соседи) ============

var _mp_initialized: bool = false
var _mp_snapshot_timer: float = 0.0
var _mp_push_timer: float = 0.0
var _mp_session_active: bool = false
var _mp_neighbors: Array = []  # загруженные сессии соседей

const MP_SNAPSHOT_INTERVAL: float = 20.0   # снимок загона каждые 20 с
const MP_PUSH_DELAY: float = 180.0         # push через 3 минуты игры
const MP_PUSH_ON_BACKGROUND: bool = true   # push при уходе в фон

## Инициализирует мультиплеер: загружает соседей и начинает запись.
## Вызывать из main.gd после Ya.initialize() и Game.start().
## Результат загрузки соседей придёт через сигнал mp_sessions_loaded.
func mp_init() -> void:
	if _mp_initialized:
		return
	_mp_initialized = true
	
	# Загружаем соседей: 4 сессии с силой ±30%
	var my_strength: int = strength()
	var strength_min: int = maxi(1, int(my_strength * 0.7))
	var strength_max: int = int(my_strength * 1.3)
	
	var meta: Dictionary = {
		"meta1": {"min": strength_min, "max": strength_max},
		"meta2": {"min": 0, "max": ZoneData.count() - 1}  # максимальная открытая зона
	}
	
	# Запускаем асинхронную загрузку, результат придёт через сигнал
	Ya.mp_init(4, meta)
	
	# Начинаем запись своей сессии
	Ya.mp_start_recording()
	_mp_session_active = true
	_mp_snapshot_timer = 0.0
	_mp_push_timer = 0.0
	
	# Подписываемся на события от Ya
	Ya.mp_transaction.connect(_on_mp_transaction)
	Ya.mp_finish.connect(_on_mp_finish)
	Ya.mp_sessions_loaded.connect(_on_mp_sessions_loaded)

func _on_mp_sessions_loaded(opponents: Array) -> void:
	_mp_neighbors = opponents

func _on_mp_transaction(opponent_id: String, transactions: Array) -> void:
	# Передаём транзакции в NeighborView через сигнал (main.gd слушает)
	mp_neighbor_transaction.emit(opponent_id, transactions)

func _on_mp_finish(opponent_id: String) -> void:
	# Сессия соседа закончилась
	mp_neighbor_finish.emit(opponent_id)


## Обновление таймеров мультиплеера. Вызывать каждый кадр из main.gd.
func mp_tick(delta: float) -> void:
	if not _mp_initialized or not _mp_session_active:
		return
	
	# Снимок загона каждые 20 с
	_mp_snapshot_timer += delta
	if _mp_snapshot_timer >= MP_SNAPSHOT_INTERVAL:
		_mp_snapshot_timer = 0.0
		_record_pen_snapshot()
	
	# Push через 3 минуты игры
	_mp_push_timer += delta
	if _mp_push_timer >= MP_PUSH_DELAY:
		_mp_push_timer = 0.0
		_try_push_session()

## Записать событие броска в таймлайн.
## Вызывать из ThrowController при приземлении еды.
func mp_record_throw(dist: float, food_idx: int) -> void:
	if not _mp_session_active:
		return
	var payload: Dictionary = {
		"t": "throw",
		"d": dist,
		"f": food_idx
	}
	Ya.mp_commit(payload)

## Попытка отправить сессию на сервер.
func _try_push_session() -> void:
	if not _mp_session_active:
		return
	var now: int = int(Time.get_unix_time_from_system())
	var last_push: int = _i("mp_last_push")
	# Не чаще раза в 60 с
	if now - last_push < 60:
		return
	
	var my_strength: int = strength()
	var zone_max: int = _calc_max_unlocked_zone()
	
	var meta: Dictionary = {
		"meta1": my_strength,
		"meta2": zone_max
	}
	
	Ya.mp_push(meta)
	Save.data["mp_last_push"] = now
	Save.save_data()

## Вызывать при уходе в фон (NOTIFICATION_APPLICATION_FOCUS_OUT в main.gd).
func mp_on_focus_out() -> void:
	if _mp_session_active and MP_PUSH_ON_BACKGROUND:
		_try_push_session()

## Вызывать при возврате из фона.
func mp_on_focus_in() -> void:
	if not _mp_session_active:
		# Возобновляем запись, если была остановлена
		Ya.mp_start_recording()
		_mp_session_active = true

## Снимок текущего состояния загона.
func _record_pen_snapshot() -> void:
	var placed: Array = placed_animals()
	var animals_data: Array = []
	
	# Берём до 10 зверей (по задаче)
	for i in range(min(placed.size(), 10)):
		var a: Dictionary = placed[i]
		animals_data.append([
			str(a["animal_id"]),
			int(a["variant"]),
			int(a["size"])
		])
	
	var payload: Dictionary = {
		"t": "pen",
		"a": animals_data
	}
	Ya.mp_commit(payload)

## Максимальная открытая зона игрока (индекс зоны, 0-4).
func _calc_max_unlocked_zone() -> int:
	var max_zone: int = 0
	for zone in ZoneData.count():
		if is_zone_complete(zone):
			max_zone = zone
		else:
			break
	return max_zone

## Получить загруженных соседей (для main.gd).
func get_mp_neighbors() -> Array:
	return _mp_neighbors
