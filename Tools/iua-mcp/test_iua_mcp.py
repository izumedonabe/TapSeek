import io
import json
import threading
import unittest
from unittest.mock import Mock
import urllib.error
import urllib.request

import iua_mcp


class IUAMcpTests(unittest.TestCase):
    def test_media_close_allows_worker_to_finish_and_is_idempotent(self):
        backend = iua_mcp.CoreDeviceMacBackend()
        proc = Mock()
        proc.poll.return_value = None
        proc.stdin.closed = False
        backend._proc = proc
        backend.close()
        backend.close()
        proc.communicate.assert_called_once()
        self.assertEqual(json.loads(proc.communicate.call_args.kwargs["input"])["op"], "close")
        proc.terminate.assert_not_called()
        proc.kill.assert_not_called()

    def test_media_close_forces_exit_only_after_timeout(self):
        backend = iua_mcp.CoreDeviceMacBackend()
        proc = Mock()
        proc.poll.return_value = None
        proc.communicate.side_effect = iua_mcp.subprocess.TimeoutExpired("driver", 6)
        backend._proc = proc
        backend.close()
        proc.terminate.assert_called_once()
        proc.wait.assert_called_once_with(timeout=2)
        self.assertIsNone(backend._proc)

    def test_mcp_stdio_tools_and_coords(self):
        backend = iua_mcp.MockDeviceBackend()
        siri = iua_mcp.SiriBridgeState()
        out = io.StringIO()
        srv = iua_mcp.IUAMcpServer(backend, siri, out_stream=out)

        init = srv.handle_message({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        self.assertEqual(init["result"]["protocolVersion"], iua_mcp.PROTOCOL_VERSION)

        listed = srv.handle_message({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        tools_by_name = {t["name"]: t for t in listed["result"]["tools"]}
        names = set(tools_by_name.keys())
        self.assertTrue(
            {
                "iphone_ax_tree",
                "iphone_focus_element",
                "iphone_ax_activate",
                "iphone_ax_visuals",
                "iphone_screenshot",
                "iphone_tap",
                "iphone_drag",
                "iphone_launch_app",
                "reply_siri",
            }
            <= names
        )
        for name in ("iphone_type", "iphone_type_text_cn", "iphone_run_actions"):
            self.assertIn("IUA Keyboard", tools_by_name[name]["description"])
        self.assertIn("clipboard", tools_by_name["iphone_type_text_cn"]["description"])
        self.assertIn("permission", tools_by_name["iphone_type_text_cn"]["description"])
        self.assertIn("type_cn overwrites the clipboard", tools_by_name["iphone_run_actions"]["description"])
        # Verify honest MCP ToolAnnotations so any Harness auto-reviewer distinguishes read-only vs risky actuation
        for ro_tool in ("iphone_ax_tree", "iphone_screenshot", "iphone_list_apps", "iphone_update_plan", "iphone_focus_element"):
            self.assertTrue(tools_by_name[ro_tool]["annotations"]["readOnlyHint"])
            self.assertFalse(tools_by_name[ro_tool]["annotations"]["destructiveHint"])
        for risky_tool in ("iphone_tap", "iphone_tap_batch", "iphone_drag", "iphone_long_press", "iphone_type", "iphone_type_text_cn", "iphone_press_key", "iphone_ax_activate"):
            self.assertTrue(tools_by_name[risky_tool]["annotations"]["destructiveHint"])
            self.assertTrue(tools_by_name[risky_tool]["annotations"]["openWorldHint"])

        ax = srv.handle_message(
            {"jsonrpc": "2.0", "id": 20, "method": "tools/call", "params": {"name": "iphone_ax_tree", "arguments": {}}}
        )
        self.assertFalse(ax["result"]["isError"])
        self.assertIn('[1] key "7"', ax["result"]["content"][0]["text"])

        foc = srv.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 21,
                "method": "tools/call",
                "params": {"name": "iphone_focus_element", "arguments": {"query": "7", "show_visuals": True}},
            }
        )
        self.assertFalse(foc["result"]["isError"])
        self.assertIn("ax_focus(None,7,True)", backend.actions)

        vis = srv.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 22,
                "method": "tools/call",
                "params": {"name": "iphone_ax_visuals", "arguments": {"enabled": False}},
            }
        )
        self.assertFalse(vis["result"]["isError"])
        self.assertIn("ax_visuals(False)", backend.actions)

        sc = srv.handle_message(
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "iphone_screenshot", "arguments": {}}}
        )
        self.assertFalse(sc["result"]["isError"])
        self.assertEqual(sc["result"]["content"][1]["type"], "image")

        tap = srv.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {"name": "iphone_tap", "arguments": {"x": 500, "y": 500}},
            }
        )
        self.assertFalse(tap["result"]["isError"])
        self.assertIn("tap(32768,32768)", backend.actions)

        launch = srv.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": {"name": "iphone_launch_app", "arguments": {"bundle_id": "com.apple.calculator"}},
            }
        )
        self.assertFalse(launch["result"]["isError"])
        self.assertIn("launch(com.apple.calculator)", backend.actions)

    def test_siri_http_channel_roundtrip_and_auth(self):
        backend = iua_mcp.MockDeviceBackend()
        notifications = []
        siri = iua_mcp.SiriBridgeState(notify_fn=lambda n: notifications.append(n))
        mcp = iua_mcp.IUAMcpServer(backend, siri, out_stream=io.StringIO())

        http_srv = iua_mcp.start_siri_http_server(
            listen_addr="127.0.0.1:0",
            siri=siri,
            siri_backend="channel",
            sync_timeout=3.0,
            token="secret-token",
            backend_args=["--backend", "mock"],
        )
        port = http_srv.server_address[1]
        try:
            # Unauthorized request must fail with 401
            bad_req = urllib.request.Request(
                f"http://127.0.0.1:{port}/siri",
                data=json.dumps({"prompt": "hi"}).encode(),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(bad_req, timeout=3)
            self.assertEqual(ctx.exception.code, 401)

            # Authorized request gets resolved via MCP `reply_siri` tool
            def responder():
                for _ in range(40):
                    if notifications:
                        req_id = notifications[0]["params"]["request_id"]
                        mcp.handle_message(
                            {
                                "jsonrpc": "2.0",
                                "id": 99,
                                "method": "tools/call",
                                "params": {
                                    "name": "reply_siri",
                                    "arguments": {"request_id": req_id, "text": "计算结果为 42"},
                                },
                            }
                        )
                        return
                    threading.Event().wait(0.05)

            t = threading.Thread(target=responder, daemon=True)
            t.start()

            ok_req = urllib.request.Request(
                f"http://127.0.0.1:{port}/siri",
                data=json.dumps({"prompt": "帮我算 7 乘 6"}).encode(),
                headers={
                    "Content-Type": "application/json",
                    "Authorization": "Bearer secret-token",
                },
                method="POST",
            )
            with urllib.request.urlopen(ok_req, timeout=5) as resp:
                self.assertEqual(resp.status, 200)
                body = json.loads(resp.read().decode("utf-8"))
                self.assertEqual(body["status"], "completed")
                self.assertEqual(body["reply"], "计算结果为 42")
                self.assertIn("response.output_text.delta", body["qwen_sse"])
                self.assertEqual(body["qwen_json"]["output_text"], "计算结果为 42")

            # Non-loopback bind without token must be rejected fail-closed
            with self.assertRaises(ValueError):
                iua_mcp.start_siri_http_server(
                    listen_addr="0.0.0.0:0",
                    siri=siri,
                    siri_backend="echo",
                    sync_timeout=1.0,
                    token="",
                    backend_args=["--backend", "mock"],
                )
        finally:
            http_srv.shutdown()
            http_srv.server_close()

    def test_qwen_responses_payload_extraction_and_batch_tap(self):
        # Apple/Qwen Responses API array input
        payload = {
            "model": "qwen-plus",
            "stream": True,
            "input": [
                {"role": "system", "content": "sys"},
                {"role": "user", "content": [{"type": "input_text", "text": "帮我打开计算器算7乘6"}]},
            ],
        }
        self.assertEqual(iua_mcp.extract_prompt_from_payload(payload), "帮我打开计算器算7乘6")

        backend = iua_mcp.MockDeviceBackend()
        srv = iua_mcp.IUAMcpServer(backend, iua_mcp.SiriBridgeState(), out_stream=io.StringIO())
        res = srv.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 7,
                "method": "tools/call",
                "params": {
                    "name": "iphone_tap_batch",
                    "arguments": {"points": [[100, 200], [500, 500]], "hold_ms": 20, "gap_ms": 0},
                },
            }
        )
        self.assertFalse(res["result"]["isError"])
        self.assertEqual(len(backend.actions), 2)

        # Verify native AX tree + visual highlight + home + Chinese pasteboard typing tools
        names = {t["name"] for t in srv.handle_message({"jsonrpc": "2.0", "id": 8, "method": "tools/list", "params": {}})["result"]["tools"]}
        self.assertTrue(
            {
                "iphone_ax_tree",
                "iphone_focus_element",
                "iphone_ax_activate",
                "iphone_ax_visuals",
                "iphone_home",
                "iphone_long_press",
                "iphone_type_text_cn",
                "iphone_list_apps",
            }
            <= names
        )

        act = srv.handle_message(
            {"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "iphone_ax_activate", "arguments": {"index": 1}}}
        )
        self.assertFalse(act["result"]["isError"])
        self.assertIn("ax_activate(1,None)", backend.actions)

    def test_plan_updates_and_sensitive_approval_flow(self):
        backend = iua_mcp.MockDeviceBackend()
        siri = iua_mcp.SiriBridgeState()
        coord = iua_mcp.AgentCoordinationState()
        http_srv = iua_mcp.start_siri_http_server(
            listen_addr="127.0.0.1:0",
            siri=siri,
            siri_backend="echo",
            sync_timeout=2.0,
            token="coord-secret",
            backend_args=["--backend", "mock"],
            coord=coord,
        )
        port = http_srv.server_address[1]
        try:
            # Child MCP forwarding to parent HTTP server via coord_url
            child_srv = iua_mcp.IUAMcpServer(
                backend,
                siri,
                out_stream=io.StringIO(),
                coord_url=f"http://127.0.0.1:{port}",
                coord_token="coord-secret",
            )
            plan_res = child_srv.handle_message(
                {
                    "jsonrpc": "2.0",
                    "id": 30,
                    "method": "tools/call",
                    "params": {
                        "name": "iphone_update_plan",
                        "arguments": {
                            "goal": "百度搜索维基百科",
                            "steps": ["打开 Safari", "输入网址并搜索", "汇报结果"],
                            "current_index": 1,
                            "status": "running",
                        },
                    },
                }
            )
            self.assertFalse(plan_res["result"]["isError"])
            snap = coord.snapshot()
            self.assertEqual(snap["plan"]["goal"], "百度搜索维基百科")
            self.assertEqual(snap["plan"]["current_index"], 1)

            # Request approval in worker thread; approve via Dynamic Island capability-nonce POST (no Bearer header!)
            result_box = []

            def ask_approval():
                r = child_srv.handle_message(
                    {
                        "jsonrpc": "2.0",
                        "id": 31,
                        "method": "tools/call",
                        "params": {
                            "name": "iphone_request_approval",
                            "arguments": {
                                "action": "发送微信消息给张三",
                                "detail": "将向张三发送：晚上七点见",
                                "risk": "high",
                                "timeout_seconds": 10,
                            },
                        },
                    }
                )
                result_box.append(r)

            t = threading.Thread(target=ask_approval, daemon=True)
            t.start()

            approval_id = ""
            for _ in range(40):
                st = coord.snapshot()
                if st["pending_approval"]:
                    approval_id = st["pending_approval"]["approval_id"]
                    break
                threading.Event().wait(0.05)
            self.assertTrue(len(approval_id) >= 16)

            approve_req = urllib.request.Request(
                f"http://127.0.0.1:{port}/agent/approval/{approval_id}",
                data=json.dumps({"decision": "allow"}).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(approve_req, timeout=3) as resp:
                self.assertEqual(resp.status, 200)
                self.assertTrue(json.loads(resp.read().decode("utf-8"))["ok"])

            t.join(timeout=3)
            self.assertEqual(len(result_box), 1)
            payload = json.loads(result_box[0]["result"]["content"][0]["text"])
            self.assertTrue(payload["approved"])
            self.assertEqual(payload["decision"], "allow")
            self.assertIsNone(coord.snapshot()["pending_approval"])
        finally:
            http_srv.shutdown()
            http_srv.server_close()

    def test_best_of_breed_cua_tools_ax_diff_filter_zoom_scroll_pipeline(self):
        backend = iua_mcp.MockDeviceBackend()
        siri = iua_mcp.SiriBridgeState()
        srv = iua_mcp.IUAMcpServer(backend, siri, out_stream=io.StringIO())

        # 1. Codex-style AX filter + diff_only
        ax1 = srv.handle_message(
            {"jsonrpc": "2.0", "id": 40, "method": "tools/call", "params": {"name": "iphone_ax_tree", "arguments": {"filter": "7|Seven"}}}
        )
        self.assertFalse(ax1["result"]["isError"])
        t1 = ax1["result"]["content"][0]["text"]
        self.assertIn('[1] key "7"', t1)
        self.assertNotIn("BackButton", t1)

        ax2 = srv.handle_message(
            {"jsonrpc": "2.0", "id": 41, "method": "tools/call", "params": {"name": "iphone_ax_tree", "arguments": {"diff_only": True}}}
        )
        self.assertFalse(ax2["result"]["isError"])
        self.assertIn("no UI changes", ax2["result"]["content"][0]["text"])

        # 2. Claude-style zoom crop + JPEG compression
        sc_zoom = srv.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 42,
                "method": "tools/call",
                "params": {"name": "iphone_screenshot", "arguments": {"region": [0, 0, 500, 500], "format": "jpeg", "max_dim": 512}},
            }
        )
        self.assertFalse(sc_zoom["result"]["isError"])
        try:
            import PIL  # noqa: F401
            self.assertEqual(sc_zoom["result"]["content"][1]["mimeType"], "image/jpeg")
        except ImportError:
            self.assertIn(sc_zoom["result"]["content"][1]["mimeType"], ("image/jpeg", "image/png"))

        # 3. Semantic scroll + wait
        scr = srv.handle_message(
            {"jsonrpc": "2.0", "id": 43, "method": "tools/call", "params": {"name": "iphone_scroll", "arguments": {"direction": "down", "amount": "medium"}}}
        )
        self.assertFalse(scr["result"]["isError"])
        self.assertTrue(any(a.startswith("drag(") for a in backend.actions))

        wt = srv.handle_message(
            {"jsonrpc": "2.0", "id": 44, "method": "tools/call", "params": {"name": "iphone_wait", "arguments": {"seconds": 0.05, "observe": "ax_diff"}}}
        )
        self.assertFalse(wt["result"]["isError"])
        self.assertEqual(len(wt["result"]["content"]), 2)

        # 4. Codex/DSH-style multi-step action pipeline in one call
        pipe = srv.handle_message(
            {
                "jsonrpc": "2.0",
                "id": 45,
                "method": "tools/call",
                "params": {
                    "name": "iphone_run_actions",
                    "arguments": {
                        "actions": [
                            {"op": "launch", "bundle_id": "com.apple.mobilesafari"},
                            {"op": "wait", "seconds": 0.05},
                            {"op": "tap", "x": 500, "y": 900},
                            {"op": "type_cn", "text": "维基百科"},
                            {"op": "key", "key": "return"},
                        ],
                        "observe_after": "ax_diff",
                    },
                },
            }
        )
        self.assertFalse(pipe["result"]["isError"])
        self.assertIn("launch(com.apple.mobilesafari)", backend.actions)
        self.assertIn("key(return)", backend.actions)
        self.assertEqual(len(pipe["result"]["content"]), 2)


if __name__ == "__main__":
    unittest.main()
