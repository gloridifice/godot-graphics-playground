extends Node3D
const AO := preload("cortao.gd")
const HISTORY_LIMITS: Array[float] = [0.0, 0.5, 0.75, 0.875, 0.95]
@onready var ao: AO = $WorldEnvironment.compositor.compositor_effects[0]
@onready var origin: Transform3D = $Camera3D.transform
var moving := false
var phase := 0.0

func _ready() -> void:
	if OS.get_cmdline_user_args().has("depth-demo"):
		ao.variant = AO.NEAR_HEAVY
		ao.history_weight_limit = 0.95
	_label()

func _unhandled_key_input(event: InputEvent) -> void:
	if not event.pressed or event.echo: return
	if event.keycode >= KEY_1 and event.keycode <= KEY_4: ao.variant = event.keycode-KEY_1
	elif event.keycode == KEY_5: ao.variant = AO.NEAR_HEAVY
	elif event.keycode == KEY_6: ao.variant = AO.FAR_HEAVY
	elif event.keycode == KEY_V: ao.display = (ao.display+1)%3
	elif event.keycode == KEY_T: ao.temporal = not ao.temporal
	elif event.keycode == KEY_H:
		var next := HISTORY_LIMITS[0]
		for limit in HISTORY_LIMITS:
			if limit > ao.history_weight_limit:
				next = limit
				break
		ao.history_weight_limit = next
	elif event.keycode == KEY_D: ao.denoise = not ao.denoise
	elif event.keycode == KEY_SPACE: moving = not moving
	_label()

func _label() -> void:
	$HUD/Label.text = "1–6: %s     V: %s     D: spatial %s     T: temporal %s\nH: history cap %.1f%%     Space: camera path" % [["Baseline 8","Baseline 16","Baseline 32","Tile Ring 8+24","Reference 128","Near:32 Mid:16 Far:8","Near:8 Mid:16 Far:32"][ao.variant],["Composite","Visibility","Sample budget" if ao.variant >= AO.NEAR_HEAVY else "Far contribution"][ao.display],"ON" if ao.denoise else "OFF","ON" if ao.temporal else "OFF",100.0*ao.history_weight_limit]

func pose(t: float) -> void:
	$Camera3D.transform = origin.translated_local(Vector3(0.55*sin(t),0,0)).rotated_local(Vector3.UP,0.12*sin(t))

func _process(delta: float) -> void:
	if moving:
		phase += delta
		pose(phase)
