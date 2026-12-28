extends GdUnitTestSuite

# A view document decides how deep these walks go, and GDScript gives up at 1024
# calls with a wrong result instead of an error the caller can see.
const DEEP := 20000


func _doc(nodes: Dictionary, chart: Variant = null) -> Dictionary:
	var doc := {"id": "v", "root": "n0", "signals": {"s": {"initial": 1}}, "nodes": nodes}
	if chart != null:
		doc["chart"] = chart
	return doc


func _with_chart(chart: Variant) -> LazilyView:
	return LazilyView.install(_doc({
		"n0": {"role": "button", "effects": {"activate": {"op": "send", "args": ["GO"]}}},
	}, chart))


func test_deep_nodes() -> void:
	var nodes := {}
	for i in DEEP:
		nodes["n%d" % i] = {"role": "region"}
		if i < DEEP - 1:
			nodes["n%d" % i]["children"] = ["n%d" % (i + 1)]
	var layout := LazilyView.install(_doc(nodes)).layout_json()
	assert_int(layout.size()).is_equal(DEEP)
	assert_str(layout[-1]["id"]).is_equal("n%d" % (DEEP - 1))


func test_layout_is_preorder() -> void:
	var view := LazilyView.install(_doc({
		"n0": {"role": "region", "children": ["a", "b"]},
		"a": {"role": "region", "children": ["a1", "a2"]},
		"b": {"role": "text"},
		"a1": {"role": "text"},
		"a2": {"role": "text"},
	}))
	var ids: Array = view.layout_json().map(func(node: Dictionary) -> String: return node["id"])
	assert_array(ids).is_equal(["n0", "a", "a1", "a2", "b"])


func test_deep_expressions_and_effects() -> void:
	var expr: Variant = {"op": "ref", "args": ["s"]}
	var effect: Variant = {"op": "set", "args": ["s", 7]}
	for i in DEEP:
		expr = {"op": "concat", "args": [expr]}
		effect = {"op": "batch", "args": [effect]}
	var view := LazilyView.install(_doc({
		"n0": {"role": "button", "text": expr, "effects": {"activate": effect}},
	}))
	assert_dict(view.expressions_json()).is_equal({"n0.text": "1"})
	assert_array(view.dispatch("n0", "activate", null)).is_equal([{"op": "set", "signal": "s", "value": 7}])
	assert_dict(view.expressions_json()).is_equal({"n0.text": "7"})


func test_nested_operands_keep_their_order() -> void:
	var ref := {"op": "ref", "args": ["s"]}
	var sum := {"op": "call", "args": ["add", 1, ref, {"op": "call", "args": ["add", ref, 3]}]}
	var cond := {"op": "eq", "args": [ref, 1]}
	var view := LazilyView.install(_doc({
		"n0": {"role": "text", "text": {"op": "concat", "args": [
			"a", sum, {"op": "if", "args": [cond, "then", "else"]},
			{"op": "if", "args": [{"op": "call", "args": ["not", cond]}, "then", "else"]},
			{"op": "trim", "args": [{"op": "concat", "args": [" ", "z", " "]}]}, true, null,
			{"op": "call", "args": ["len", "four"]},
		]}},
	}))
	assert_dict(view.expressions_json()).is_equal({"n0.text": "a6thenelseztrue4"})


func test_batch_runs_in_document_order() -> void:
	var view := LazilyView.install(_doc({"n0": {"role": "button", "effects": {"activate": {
		"op": "batch", "args": [
			{"op": "set", "args": ["s", 2]},
			{"op": "batch", "args": [{"op": "set", "args": ["s", 3]}, {"op": "set", "args": ["s", 4]}]},
			{"op": "set", "args": ["s", 5]},
		],
	}}}}))
	var values: Array = view.dispatch("n0", "activate", null).map(
		func(record: Dictionary) -> int: return record["value"])
	assert_array(values).is_equal([2, 3, 4, 5])


func test_deep_chart() -> void:
	var states := {}
	for i in DEEP:
		states["s%d" % i] = {}
		if i > 0:
			states["s%d" % i]["parent"] = "s%d" % (i - 1)
		if i < DEEP - 1:
			states["s%d" % i]["initial"] = "s%d" % (i + 1)
	assert_array(_with_chart({"initial": "s0", "states": states}).chart_json()).is_equal(
		["s%d" % (DEEP - 1)])


# `send` calls the chart with an empty guard map, and an unresolved guard is false.
func test_a_guarded_transition_does_not_fire() -> void:
	var view := _with_chart({"initial": "a", "states": {
		"a": {"on": {"GO": {"target": "b", "guard": "ready"}}}, "b": {},
	}})
	view.dispatch("n0", "activate", null)
	assert_array(view.chart_json()).is_equal(["a"])


func test_a_blocked_guard_leaves_the_event_to_the_parent() -> void:
	var view := _with_chart({"initial": "p", "states": {
		"p": {"initial": "a", "on": {"GO": {"target": "c"}}},
		"a": {"parent": "p", "on": {"GO": {"target": "b", "guard": "ready"}}},
		"b": {"parent": "p"},
		"c": {},
	}})
	view.dispatch("n0", "activate", null)
	assert_array(view.chart_json()).is_equal(["c"])


# docs/state-charts.md: a subset refuses what it does not run, explicitly.
func test_refused_charts() -> void:
	var on_go := func(transition: Variant) -> Dictionary:
		return {"initial": "a", "states": {"a": {"on": {"GO": transition}}}}
	var refused := {
		"parallel": {"initial": "p", "states": {"p": {"parallel": true}, "r": {"parent": "p"}}},
		"history": {"initial": "p", "states": {"p": {"initial": "a"}, "a": {"parent": "p"}, "h": {"parent": "p", "history": "deep"}}},
		"final": {"initial": "a", "states": {"a": {"kind": "final"}}},
		"unknown kind": {"initial": "a", "states": {"a": {"kind": "banana"}}},
		"contradictory kind": {"initial": "a", "states": {"a": {"kind": "compound"}}},
		"entry action": {"initial": "a", "states": {"a": {"entry": ["log"]}}},
		"transition action": on_go.call({"target": "a", "action": ["log"]}),
		"expression guard": on_go.call({"target": "a", "guard": {"expr": "x > 1"}}),
		"undeclared target": on_go.call("ghost"),
		"transition without target": on_go.call({"guard": "ready"}),
		"undeclared initial": {"initial": "ghost", "states": {"a": {}}},
		"undeclared parent": {"initial": "a", "states": {"a": {"parent": "ghost"}}},
		"compound without initial": {"initial": "p", "states": {"p": {}, "a": {"parent": "p"}}},
		"initial cycle": {"initial": "a", "states": {"a": {"initial": "b"}, "b": {"parent": "a", "initial": "a"}, "c": {"parent": "b"}}},
		"parent cycle": {"initial": "c", "states": {"a": {"parent": "b", "initial": "c"}, "b": {"parent": "a", "initial": "c"}, "c": {}}},
		"no states": {"initial": "a"},
	}
	for name: String in refused:
		assert_bool(_with_chart(refused[name])._ctx == null).override_failure_message(
			"%s must be refused" % name).is_true()
