class_name LazilyView
extends RefCounted

var _ctx: LazilyContext
var _scope: LazilyScope
var _root: String
var _nodes: Dictionary = {}
var _signals: Dictionary = {}
var _exprs: Dictionary = {}
var _effects: Dictionary = {}
var _chart: Dictionary = {}
var _has_chart := false
var _leaf := ""
var _payload: Dictionary = {}
var _in_effect := false
var _bad := false


static func install(doc: Dictionary) -> LazilyView:
	var view := LazilyView.new()
	view._populate(doc)
	return view


func signals_json() -> Dictionary:
	var out := {}
	for id: String in _signals:
		out[id] = _unwrap((_signals[id] as LazilySource).peek())
	return out


func expressions_json() -> Dictionary:
	var out := {}
	for id: String in _exprs:
		out[id] = _unwrap((_exprs[id] as LazilyComputed).peek())
	return out


func layout_json() -> Array:
	var out: Array = []
	_walk(out, _root)
	return out


func chart_json():
	if not _has_chart:
		return null
	return [_leaf]


func dispatch(node: String, event: String, value: Variant) -> Array:
	if not _events.has(event):
		_fail("unknown event %s" % event)
		return []
	if not _nodes.has(node):
		_fail("unknown node %s" % node)
		return []
	var stored: Dictionary = _effects.get(node, {})
	if not stored.has(event):
		return []
	_payload = _literal(value)
	_in_effect = true
	var trace: Array = []
	_exec(stored[event], trace)
	_in_effect = false
	return trace


func _populate(doc: Dictionary) -> void:
	_allow(doc, ["id", "root", "signals", "nodes", "chart"], "view")
	if str(doc.get("id", "")) == "":
		_fail("empty id")
		return
	_root = str(doc.get("root", ""))
	if _root == "":
		_fail("empty root")
		return
	var signals_doc: Dictionary = doc.get("signals", {})
	var nodes_doc: Dictionary = doc.get("nodes", {})
	if nodes_doc.is_empty():
		_fail("empty nodes")
		return
	_has_chart = doc.has("chart")
	if _has_chart and typeof(doc["chart"]) != TYPE_DICTIONARY:
		_fail("chart must be an object")
		return
	var initials := {}
	for sid: String in signals_doc:
		var sig: Dictionary = signals_doc[sid]
		_allow(sig, ["initial"], "signal")
		initials[sid] = _literal(sig["initial"])
	var expr_docs: Array = []
	for nid: String in nodes_doc:
		var node: Dictionary = nodes_doc[nid]
		_allow(node, ["role", "children", "layout", "text", "bind", "hidden", "disabled", "effects"], nid)
		var role := str(node.get("role", ""))
		if not _roles.has(role):
			_fail("unknown role %s" % role)
			return
		var children: Array = []
		if node.has("children"):
			children = _children(nid, node["children"])
		var flow = null
		if node.has("layout"):
			flow = _layout(nid, node["layout"])
		if node.has("bind"):
			var bind := str(node["bind"])
			if bind == "" or not initials.has(bind):
				_fail("bad bind %s" % bind)
				return
		if node.has("text"):
			_standing("text", nid, node["text"], expr_docs, initials, true)
		if node.has("hidden"):
			_standing("hidden", nid, node["hidden"], expr_docs, initials, false)
		if node.has("disabled"):
			_standing("disabled", nid, node["disabled"], expr_docs, initials, false)
		if node.has("effects"):
			var effects: Dictionary = node["effects"]
			_allow(effects, ["activate", "change", "submit"], "effects")
			for event: String in effects:
				_validate_effect(effects[event], initials, _has_chart)
			if not effects.is_empty():
				_effects[nid] = effects
		_nodes[nid] = {"role": role, "children": children, "flow": flow}
	if not _nodes.has(_root):
		_fail("missing root")
		return
	var reached := {}
	_check_tree(reached)
	if reached.size() != _nodes.size():
		_fail("orphan")
	if _has_chart:
		_chart = doc["chart"]
		_check_chart()
	if _bad:
		return
	_ctx = LazilyContext.new()
	_scope = _ctx.scope()
	for sid: String in initials:
		_signals[sid] = _ctx.source(initials[sid])
	for doc_expr: Dictionary in expr_docs:
		_eval(doc_expr["expr"], null, false)
	for doc_expr: Dictionary in expr_docs:
		var expr: Dictionary = doc_expr["expr"]
		var key: String = doc_expr["key"]
		_exprs[key] = _ctx.computed(func(compute: LazilyCompute) -> Dictionary:
			return _eval(expr, compute, false)
		)
	if _has_chart:
		_leaf = _enter(_chart["initial"])
	_scope.effect(func(compute: LazilyCompute) -> void:
		if not _exprs.is_empty():
			for key: String in _exprs:
				compute.read(_exprs[key])
		else:
			for key: String in _signals:
				compute.read(_signals[key])
	)


func _standing(field: String, nid: String, raw: Variant, docs: Array, signals: Dictionary, text: bool) -> void:
	var expr: Dictionary = {}
	if text and typeof(raw) == TYPE_STRING:
		expr = {"op": "lit", "args": [raw]}
	elif not text and typeof(raw) == TYPE_BOOL:
		expr = {"op": "lit", "args": [raw]}
	elif typeof(raw) == TYPE_DICTIONARY:
		_validate_expr(raw, signals, false)
		expr = raw
	else:
		_fail("%s must be a literal or expression" % field)
		return
	docs.append({"key": "%s.%s" % [nid, field], "expr": expr})


## Evaluates with an explicit stack: an expression nests as deep as its document
## does, and GDScript gives up at 1024 calls. Each frame is
## [op, args, operands evaluated so far].
func _eval(expr: Dictionary, compute: LazilyCompute, in_effect: bool) -> Dictionary:
	var frames: Array = [[str(expr.get("op", "")), expr.get("args", []), []]]
	while true:
		var frame: Array = frames.back()
		var values: Array = frame[2]
		var next := _operand(frame[0], frame[1], values)
		if next >= 0:
			var arg: Variant = frame[1][next]
			if typeof(arg) == TYPE_DICTIONARY:
				frames.append([str(arg.get("op", "")), arg.get("args", []), []])
			else:
				values.append(_literal(arg))
			continue
		var out := _apply(frame[0], frame[1], values, compute, in_effect)
		frames.pop_back()
		if frames.is_empty():
			return out
		(frames.back()[2] as Array).append(out)
	return _box_null()


## The index of the operand to evaluate next, or -1 when the op can be applied.
func _operand(op: String, args: Array, values: Array) -> int:
	var count := values.size()
	match op:
		"if":
			if count == 0:
				return 0
			if count == 1 and values[0]["k"] == "bool":
				return 1 if values[0]["v"] else 2
		"eq":
			return count if count < 2 else -1
		"trim":
			return count if count < 1 else -1
		"concat":
			return count if count < args.size() else -1
		"call":
			match str(args[0]):
				"not", "len":
					return 1 if count == 0 else -1
				"add":
					return count + 1 if count + 1 < args.size() else -1
	return -1


func _apply(op: String, args: Array, values: Array, compute: LazilyCompute, in_effect: bool) -> Dictionary:
	match op:
		"lit":
			return _literal(args[0])
		"ref":
			return _read(str(args[0]), compute)
		"call":
			return _call(str(args[0]), values, in_effect)
		"if":
			if values.size() < 2:
				_fail("if cond")
				return _box_null()
			return values[1]
		"eq":
			var left: Dictionary = values[0]
			var right: Dictionary = values[1]
			return _box_bool(left["k"] == right["k"] and left.get("v", null) == right.get("v", null))
		"concat":
			var parts := PackedStringArray()
			for value: Dictionary in values:
				parts.append(_stringify(value))
			return _box_str("".join(parts))
		"trim":
			return _box_str(_stringify(values[0]).strip_edges())
		_:
			_fail("unknown expr %s" % op)
			return _box_null()


func _call(name: String, values: Array, in_effect: bool) -> Dictionary:
	match name:
		"event":
			if not in_effect:
				_fail("event outside effect")
				return _box_null()
			return _payload
		"not":
			return _box_bool(not bool(values[0]["v"]))
		"add":
			var sum := 0
			for value: Dictionary in values:
				sum += int(value["v"])
			return _box_int(sum)
		"len":
			return _box_int(str(values[0]["v"]).length())
		_:
			_fail("unknown call %s" % name)
			return _box_null()


func _arg(value: Variant, compute: LazilyCompute, in_effect: bool) -> Dictionary:
	if typeof(value) == TYPE_DICTIONARY:
		return _eval(value, compute, in_effect)
	return _literal(value)


func _read(sid: String, compute: LazilyCompute) -> Dictionary:
	var src: LazilySource = _signals[sid]
	if compute == null:
		return src.peek()
	return compute.read(src)


func _exec(root: Dictionary, trace: Array) -> void:
	var pending: Array = [root]
	while not pending.is_empty():
		var effect: Dictionary = pending.pop_back()
		var op := str(effect.get("op", ""))
		var args: Array = effect.get("args", [])
		if op == "set":
			var sid := str(args[0])
			var value := _arg(args[1], null, true)
			(_signals[sid] as LazilySource).set_value(value)
			trace.append({"op": "set", "signal": sid, "value": _unwrap(value)})
		elif op == "send":
			var record := {"op": "send", "event": str(args[0])}
			if args.size() == 2:
				record["payload"] = _unwrap(_arg(args[1], null, true))
			_send(str(args[0]))
			trace.append(record)
		elif op == "batch":
			for i in range(args.size() - 1, -1, -1):
				pending.append(args[i])


func _send(event: String) -> void:
	if not _has_chart:
		return
	var id := _leaf
	while id != "":
		var node: Dictionary = _chart["states"][id]
		var on: Dictionary = node.get("on", {})
		if on.has(event):
			var transition: Variant = on[event]
			# `send` calls the chart with an empty guard map, and an unresolved
			# guard is false: the event goes on to the enclosing state.
			if typeof(transition) == TYPE_STRING:
				_leaf = _enter(transition)
				return
			if not transition.has("guard"):
				_leaf = _enter(transition["target"])
				return
		id = node.get("parent", "")


func _enter(id: String) -> String:
	while _chart["states"][id].has("initial"):
		id = _chart["states"][id]["initial"]
	return id


## This binding runs single-region charts without actions. The chart must say
## no more than that: docs/state-charts.md has a subset refuse the rest
## explicitly, and every id must name a declared state.
func _check_chart() -> void:
	_allow(_chart, ["$schema", "id", "initial", "states"], "chart")
	if typeof(_chart.get("states")) != TYPE_DICTIONARY:
		_fail("chart states must be an object")
		return
	var states: Dictionary = _chart["states"]
	var parents := {}
	for id: String in states:
		if typeof(states[id]) != TYPE_DICTIONARY:
			_fail("state %s must be an object" % id)
			return
		if states[id].has("parent"):
			_check_state_id(states[id]["parent"], "parent of %s" % id)
			parents[states[id]["parent"]] = true
	_check_state_id(_chart.get("initial"), "chart initial")
	for id: String in states:
		var state: Dictionary = states[id]
		_allow(state, ["parent", "kind", "initial", "parallel", "on"], "state %s" % id)
		if typeof(state.get("parallel", false)) != TYPE_BOOL or state.get("parallel", false):
			_fail("state %s: parallel is not supported" % id)
		var kind := "compound" if parents.has(id) else "atomic"
		if state.has("kind") and (typeof(state["kind"]) != TYPE_STRING or state["kind"] != kind):
			_fail("state %s: bad or unsupported kind" % id)
		if state.has("initial"):
			_check_state_id(state["initial"], "initial of %s" % id)
		if state.has("initial") != parents.has(id):
			_fail("state %s: exactly the states with children declare initial" % id)
		if typeof(state.get("on", {})) != TYPE_DICTIONARY:
			_fail("state %s: on must be an object" % id)
			continue
		var on: Dictionary = state.get("on", {})
		for event: String in on:
			_check_transition(on[event], "%s on %s" % [id, event])
	if not _bad:
		_check_acyclic("parent")
		_check_acyclic("initial")


func _check_transition(transition: Variant, what: String) -> void:
	if typeof(transition) == TYPE_DICTIONARY:
		_allow(transition, ["target", "guard", "internal"], what)
		if typeof(transition.get("guard", "")) != TYPE_STRING:
			_fail("%s: only named guards are supported" % what)
		if typeof(transition.get("internal", false)) != TYPE_BOOL:
			_fail("%s: internal must be a boolean" % what)
		transition = transition.get("target")
	_check_state_id(transition, what)


func _check_state_id(id: Variant, what: String) -> void:
	if typeof(id) != TYPE_STRING or not _chart["states"].has(id):
		_fail("%s must name a declared state" % what)


func _check_acyclic(link: String) -> void:
	var states: Dictionary = _chart["states"]
	var seen := {}
	for start: String in states:
		var id := start
		while id != "" and not seen.has(id):
			seen[id] = start
			id = states[id].get(link, "")
		if id != "" and seen[id] == start:
			_fail("chart %s cycle at %s" % [link, id])
			return


func _walk(out: Array, root: String) -> void:
	var pending: Array = [root]
	while not pending.is_empty():
		var id: String = pending.pop_back()
		var node: Dictionary = _nodes[id]
		var children: Array = node["children"]
		out.append({
			"id": id,
			"role": node["role"],
			"children": children,
			"flow": node["flow"],
		})
		for i in range(children.size() - 1, -1, -1):
			pending.append(children[i])


func _children(nid: String, raw: Variant) -> Array:
	var seen := {}
	for child: Variant in raw:
		var text := str(child)
		if text == "" or seen.has(text):
			_fail("bad child of %s" % nid)
		seen[text] = true
	return seen.keys()


func _layout(nid: String, raw: Dictionary):
	_allow(raw, ["flow", "align", "grow"], nid)
	var flow = null
	if raw.has("flow"):
		flow = str(raw["flow"])
		if not _flows.has(flow):
			_fail("unknown flow")
	if raw.has("align") and not _aligns.has(str(raw["align"])):
		_fail("unknown align")
	if raw.has("grow"):
		var grow := _literal(raw["grow"])
		if grow["k"] != "int" or int(grow["v"]) < 0:
			_fail("bad grow %s" % nid)
	return flow


func _check_tree(reached: Dictionary) -> void:
	var pending: Array = [_root]
	while not pending.is_empty():
		var id: String = pending.pop_back()
		if reached.has(id):
			_fail("bad tree %s" % id)
			return
		reached[id] = true
		for child: String in _nodes[id]["children"]:
			if not _nodes.has(child):
				_fail("dangling %s" % child)
				return
			pending.append(child)


func _validate_effect(root: Dictionary, signals: Dictionary, has_chart: bool) -> void:
	var pending: Array = [root]
	while not pending.is_empty():
		var effect: Dictionary = pending.pop_back()
		var op := str(effect.get("op", ""))
		if not _effect_ops.has(op):
			_fail("unknown effect %s" % op)
			return
		var args: Array = effect.get("args", [])
		if op == "set":
			if not signals.has(str(args[0])):
				_fail("unknown signal")
			_validate_arg(args[1], signals, true)
		elif op == "send":
			if not has_chart:
				_fail("send without chart")
			if args.size() == 2:
				_validate_arg(args[1], signals, true)
		else:
			pending.append_array(args)


func _validate_expr(root: Dictionary, signals: Dictionary, in_effect: bool) -> void:
	var pending: Array = [root]
	while not pending.is_empty():
		_validate_op(pending.pop_back(), signals, in_effect, pending)


## Checks one expression node and adds its nested expressions to `pending`.
func _validate_op(expr: Dictionary, signals: Dictionary, in_effect: bool, pending: Array) -> void:
	var op := str(expr.get("op", ""))
	if not _expr_ops.has(op):
		_fail("unknown expr %s" % op)
		return
	var args: Array = expr.get("args", [])
	if op == "lit" or op == "ref" or op == "trim":
		if args.size() != 1:
			_fail("%s arity" % op)
			return
	elif op == "eq":
		if args.size() != 2:
			_fail("eq arity")
			return
	elif op == "if":
		if args.size() != 3:
			_fail("if arity")
			return
	if op == "ref":
		if not signals.has(str(args[0])):
			_fail("unknown signal")
		return
	if op == "call":
		var name := str(args[0])
		if not _calls.has(name):
			_fail("unknown call %s" % name)
		if name == "event" and not in_effect:
			_fail("event outside effect")
		for i in range(1, args.size()):
			_validate_operand(args[i], pending)
		return
	if op == "lit":
		_literal(args[0])
		return
	for arg: Variant in args:
		_validate_operand(arg, pending)


func _validate_operand(value: Variant, pending: Array) -> void:
	if typeof(value) == TYPE_DICTIONARY:
		pending.append(value)
	else:
		_literal(value)


func _validate_arg(value: Variant, signals: Dictionary, in_effect: bool) -> void:
	if typeof(value) == TYPE_DICTIONARY:
		_validate_expr(value, signals, in_effect)
	else:
		_literal(value)


func _literal(value: Variant) -> Dictionary:
	if value == null:
		return _box_null()
	match typeof(value):
		TYPE_BOOL:
			return _box_bool(value)
		TYPE_INT:
			return _box_int(value)
		TYPE_FLOAT:
			return _box_int(int(value))
		TYPE_STRING:
			return _box_str(value)
		_:
			_fail("bad literal")
			return _box_null()


func _unwrap(value: Dictionary) -> Variant:
	if value["k"] == "null":
		return null
	return value["v"]


func _stringify(value: Dictionary) -> String:
	match value["k"]:
		"bool":
			return "true" if value["v"] else "false"
		"int":
			return str(value["v"])
		"str":
			return str(value["v"])
		_:
			return ""


func _fail(message: String) -> void:
	_bad = true
	push_error(message)


func _box_null() -> Dictionary:
	return {"k": "null"}


func _box_bool(value: bool) -> Dictionary:
	return {"k": "bool", "v": value}


func _box_int(value: int) -> Dictionary:
	return {"k": "int", "v": value}


func _box_str(value: String) -> Dictionary:
	return {"k": "str", "v": value}


func _allow(obj: Dictionary, keys: Array, what: String) -> void:
	for key: Variant in obj:
		if str(key) not in keys:
			_fail("%s unknown field %s" % [what, str(key)])


const _roles := {"text": true, "button": true, "field": true, "list": true, "region": true}
const _flows := {"row": true, "column": true, "stack": true}
const _aligns := {"start": true, "center": true, "end": true, "stretch": true}
const _events := {"activate": true, "change": true, "submit": true}
const _expr_ops := {"lit": true, "ref": true, "call": true, "if": true, "eq": true, "concat": true, "trim": true}
const _effect_ops := {"set": true, "batch": true, "send": true}
const _calls := {"event": true, "not": true, "add": true, "len": true}
