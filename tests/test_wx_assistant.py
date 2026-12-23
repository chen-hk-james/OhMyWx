#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""wx-assistant.py 单元测试：日程/待办 LLM op（skip/update/insert）判别与回复解析兜底。

全部使用合成数据：
- 不读真实 keys.toml / 微信数据库
- 不调真实 LLM（monkeypatch call_llm）
- /api/existing_items 端点测试在 127.0.0.1 随机端口起本地 HTTP 服务，不碰 9300 正式端口

运行：/usr/bin/python3 -m unittest tests.test_wx_assistant -v
（在仓库根目录执行；tests/ 无 __init__.py 时用 discover 也可以）
"""
import importlib.util
import json
import threading
import time
import unittest
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

_spec = importlib.util.spec_from_file_location("wx_assistant_under_test", ROOT / "wx-assistant.py")
wa = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(wa)

TEST_CFG = {"api_key": "test-key", "base_url": "http://127.0.0.1:9"}


def fake_llm(raw_output):
    """返回一个代替 wa.call_llm 的函数，记录收到的 messages。"""
    calls = []

    def _fake(cfg, messages, **kw):
        calls.append(messages)
        return raw_output

    _fake.calls = calls
    return _fake


class TestNormOp(unittest.TestCase):
    def test_valid_ops_case_insensitive(self):
        for raw, want in [("insert", "insert"), ("UPDATE", "update"),
                          ("Skip", "skip"), ("  skip ", "skip")]:
            self.assertEqual(wa._norm_op(raw), want)

    def test_invalid_defaults_to_insert(self):
        for raw in [None, "", "delete", "merge", 123, ["skip"]]:
            self.assertEqual(wa._norm_op(raw), "insert")


class TestExistingBlock(unittest.TestCase):
    def setUp(self):
        with wa._existing_items_lock:
            wa._existing_items.clear()

    def test_empty_talker_and_empty_snapshot(self):
        self.assertEqual(wa._existing_block("", "reminders"), "已有日程（待确认）：\n（无）")
        self.assertEqual(wa._existing_block("wxid_x", "todos"), "已有待办：\n（无）")

    def test_reminders_format(self):
        wa._existing_items["wxid_x"] = {"reminders": [{"title": "周会", "dt": "2026-12-23 15:00"}],
                                        "todos": []}
        out = wa._existing_block("wxid_x", "reminders")
        self.assertIn("1. 周会 @ 2026-12-23 15:00", out)

    def test_todos_format(self):
        wa._existing_items["wxid_x"] = {"reminders": [],
                                        "todos": [{"title": "写周报", "due": "周五", "owner": "我", "priority": "高"}]}
        out = wa._existing_block("wxid_x", "todos")
        self.assertIn("1. [高] 写周报（我，周五）", out)

    def test_truncates_at_30(self):
        wa._existing_items["wxid_x"] = {"reminders": [{"title": f"事项{i}", "dt": "2026-12-23 10:00"}
                                                      for i in range(35)],
                                        "todos": []}
        lines = wa._existing_block("wxid_x", "reminders").splitlines()
        self.assertEqual(len(lines), 31)  # 标题行 + 30 条
        self.assertIn("30. 事项29", "\n".join(lines))
        self.assertNotIn("事项30 @", "\n".join(lines))


class TestExtractSuggestions(unittest.TestCase):
    """三层兜底：正常 JSON → 多段数组回退 → 行内逐字段提取，绝不发 raw JSON。"""

    def test_normal_json_array(self):
        raw = '[{"reply":"可以先约面","reason":"4年经验匹配"}]'
        out = wa.extract_suggestions(raw)
        self.assertEqual(out, [{"reply": "可以先约面", "reason": "4年经验匹配"}])

    def test_greedy_match_spans_multiple_arrays(self):
        # 第一个数组残缺（引号未闭合），贪婪 \[.*\] 会跨到文末解析失败，
        # 非贪婪逐段重试应跳过残段、捞到后面完整的数组
        raw = '思考 [{"reply":"坏掉的] 然后 [{"reply":"好的回复","reason":"r"}] 尾巴'
        out = wa.extract_suggestions(raw)
        self.assertEqual(out[0]["reply"], "好的回复")

    def test_unescaped_quotes_in_reason_falls_back_to_field_extract(self):
        # reason 内含裸引号导致整体 json.loads 失败 → 逐字段提取 reply，绝不把 JSON 原文当回复
        raw = '[{"reply":"亓文举这份可以先约面","reason":"其"亓"的追问","x":1}]'
        out = wa.extract_suggestions(raw)
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]["reply"], "亓文举这份可以先约面")
        self.assertNotIn('"reply"', out[0]["reply"])
        self.assertNotIn("[{", out[0]["reply"])

    def test_plain_text_lines_fallback(self):
        raw = "1. 直接回好的\n2. 约明天下午三点"
        out = wa.extract_suggestions(raw)
        self.assertEqual([x["reply"] for x in out], ["直接回好的", "约明天下午三点"])

    def test_respects_n_limit(self):
        raw = '[{"reply":"a"},{"reply":"b"},{"reply":"c"}]'
        self.assertEqual(len(wa.extract_suggestions(raw, n=2)), 2)


class TestExtractReminderOp(unittest.TestCase):
    def setUp(self):
        self._orig_llm = wa.call_llm
        self._orig_kb = wa.prepend_knowledge_context
        wa.prepend_knowledge_context = lambda cfg, q, u, top_k=5: (u, [])
        with wa._existing_items_lock:
            wa._existing_items.clear()

    def tearDown(self):
        wa.call_llm = self._orig_llm
        wa.prepend_knowledge_context = self._orig_kb

    def test_op_and_target_parsed_and_normalized(self):
        wa.call_llm = fake_llm('{"found":true,"title":"周会","datetime":"2026-12-23 15:00",'
                               '"op":"UPDATE","target":"周会（旧时间）"}')
        rem = wa.extract_reminder("明天下午三点开周会", cfg=TEST_CFG, contact="wxid_x")
        self.assertTrue(rem["found"])
        self.assertEqual(rem["op"], "update")
        self.assertEqual(rem["target"], "周会（旧时间）")

    def test_existing_block_injected_into_prompt(self):
        wa._existing_items["wxid_x"] = {"reminders": [{"title": "周会", "dt": "2026-12-22 15:00"}],
                                        "todos": []}
        f = fake_llm('{"found":false}')
        wa.call_llm = f
        wa.extract_reminder("改到明天", cfg=TEST_CFG, contact="wxid_x")
        system = f.calls[0][0]["content"]
        self.assertIn("已有日程（待确认）", system)
        self.assertIn("周会 @ 2026-12-22 15:00", system)

    def test_missing_op_defaults_insert(self):
        wa.call_llm = fake_llm('{"found":true,"title":"体检","datetime":"2026-12-25 09:00"}')
        rem = wa.extract_reminder("周五上午体检", cfg=TEST_CFG, contact="wxid_x")
        self.assertEqual(rem["op"], "insert")
        self.assertEqual(rem["target"], "")

    def test_invalid_json_returns_not_found(self):
        wa.call_llm = fake_llm("模型瞎说的没有 JSON")
        self.assertFalse(wa.extract_reminder("明天见", cfg=TEST_CFG, contact="wxid_x")["found"])


class TestExtractTodosOp(unittest.TestCase):
    def setUp(self):
        self._orig_llm = wa.call_llm
        self._orig_kb = wa.prepend_knowledge_context
        wa.prepend_knowledge_context = lambda cfg, q, u, top_k=5: (u, [])
        with wa._existing_items_lock:
            wa._existing_items.clear()

    def tearDown(self):
        wa.call_llm = self._orig_llm
        wa.prepend_knowledge_context = self._orig_kb

    def test_items_carry_op_and_target(self):
        wa.call_llm = fake_llm(json.dumps([
            {"title": "写周报", "priority": "高", "op": "skip"},
            {"title": "周报改到周五", "priority": "高", "op": "update", "target": "写周报"},
            {"title": "新任务", "priority": "中"},
        ], ensure_ascii=False))
        res = wa.extract_todos("wxid_x", text="周报周五再交，另有个新任务", cfg=TEST_CFG)
        items = res["items"] if isinstance(res, dict) and "items" in res else res
        by_title = {it["title"]: it for it in items}
        self.assertEqual(by_title["写周报"]["op"], "skip")
        self.assertEqual(by_title["周报改到周五"]["op"], "update")
        self.assertEqual(by_title["周报改到周五"]["target"], "写周报")
        self.assertEqual(by_title["新任务"]["op"], "insert")

    def test_invalid_priority_falls_back_to_medium(self):
        wa.call_llm = fake_llm('[{"title":"x","priority":"urgent"}]')
        res = wa.extract_todos("wxid_x", text="x", cfg=TEST_CFG)
        items = res["items"] if isinstance(res, dict) and "items" in res else res
        self.assertEqual(items[0]["priority"], "中")


class TestExistingItemsEndpoint(unittest.TestCase):
    """POST /api/existing_items 清洗逻辑：字段截断、30 条上限、类型容错。"""

    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), wa.Handler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        with wa._existing_items_lock:
            wa._existing_items.clear()

    def _post(self, payload):
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/api/existing_items",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"}, method="POST")
        with urllib.request.urlopen(req, timeout=5) as r:
            return json.load(r)

    def test_clean_and_truncate(self):
        self._post({"talker": "wxid_ep", "talker_name": "忽略我",
                    "reminders": [{"title": "长" * 200, "dt": "2026-12-23 15:00", "junk": "x"}] * 35,
                    "todos": [{"title": "t", "due": "d", "owner": "o", "priority": "高"},
                              "not-a-dict", None]})
        with wa._existing_items_lock:
            snap = wa._existing_items["wxid_ep"]
        self.assertEqual(len(snap["reminders"]), 30)
        self.assertEqual(len(snap["reminders"][0]["title"]), 80)
        self.assertNotIn("junk", snap["reminders"][0])
        self.assertEqual(len(snap["todos"]), 1)
        self.assertEqual(set(snap["todos"][0].keys()), {"title", "due", "owner", "priority"})

    def test_empty_talker_ignored(self):
        self._post({"talker": "", "reminders": [{"title": "x", "dt": "y"}]})
        with wa._existing_items_lock:
            self.assertEqual(wa._existing_items, {})

    def test_roundtrip_into_existing_block(self):
        self._post({"talker": "wxid_ep",
                    "reminders": [{"title": "周会", "dt": "2026-12-23 15:00"}],
                    "todos": [{"title": "写周报", "due": "周五", "owner": "我", "priority": "高"}]})
        self.assertIn("周会 @ 2026-12-23 15:00", wa._existing_block("wxid_ep", "reminders"))
        self.assertIn("[高] 写周报（我，周五）", wa._existing_block("wxid_ep", "todos"))


class TestVoiceIntent(unittest.TestCase):
    """语音意图过滤（monkeypatch call_llm，不起真实服务）。"""

    LLM_CFG = {"voice_intent": {"judge": "llm", "enabled": True, "timeout_s": 10,
                                "base_url": "http://127.0.0.1:9", "model": "m"}}

    def setUp(self):
        wa.consume_voice_command()      # 清残留
        self._orig = wa.call_llm
        self._orig_cfg = wa.load_config
        wa.load_config = lambda: dict(self.LLM_CFG)   # 封闭配置，judge=llm 走旧路径
        self.addCleanup(setattr, wa, "call_llm", self._orig)
        self.addCleanup(setattr, wa, "load_config", self._orig_cfg)

    def _wait_cmd(self, timeout=3.0):
        t0 = time.time()
        while time.time() - t0 < timeout:
            item = wa.consume_voice_command()
            if item:
                return item
            time.sleep(0.02)
        return None

    def test_related_sets_command(self):
        wa.call_llm = fake_llm('{"related": true, "text": "给维达发一个文件"}')
        wa.push_voice_transcript("s1", "对v的发一个文件", True, time.time())
        item = self._wait_cmd()
        self.assertIsNotNone(item)
        self.assertEqual(item["text"], "给维达发一个文件")

    def test_unrelated_no_command(self):
        wa.call_llm = fake_llm('{"related": false, "text": ""}')
        wa.push_voice_transcript("s1", "今天天气不错", True, time.time())
        self.assertIsNone(self._wait_cmd())

    def test_bad_json_no_command(self):
        wa.call_llm = fake_llm("抱歉，我无法判断")
        wa.push_voice_transcript("s1", "任意内容", True, time.time())
        self.assertIsNone(self._wait_cmd())

    def test_para_item_skipped(self):
        f = fake_llm('{"related": true, "text": "不应被调用"}')
        wa.call_llm = f
        wa.push_voice_transcript("s1", "整段合并文本", True, time.time(), para=True)
        time.sleep(0.4)
        self.assertEqual(f.calls, [])               # para 不触发意图判别
        self.assertIsNone(wa.consume_voice_command())

    def test_queue_drop_when_lock_busy(self):
        """上一条判别卡住时，新 utterance 等不到锁直接丢弃，不排队。"""
        f = fake_llm('{"related": true, "text": "不应被调用"}')
        wa.call_llm = f
        wa._VOICE_INTENT_LOCK.acquire()
        try:
            wa.push_voice_transcript("s1", "锁被占时应丢弃", True, time.time())
            time.sleep(0.3)
            self.assertEqual(f.calls, [])
            self.assertIsNone(wa.consume_voice_command())
        finally:
            wa._VOICE_INTENT_LOCK.release()

    def test_hard_deadline_on_hanging_llm(self):
        """call_llm 挂死（socket 超时失效场景）时，join 超时丢弃本条。"""
        def hang(cfg, messages, **kw):
            time.sleep(5)
            return '{"related": true, "text": "不应到达"}'
        wa.call_llm = hang
        orig_cfg = wa._voice_intent_cfg
        wa._voice_intent_cfg = lambda: {"enabled": True, "judge": "llm", "correct": True,
                                        "base_url": "http://x", "model": "m",
                                        "api_key": "", "timeout_s": 0.3}
        try:
            t0 = time.time()
            wa.push_voice_transcript("s1", "挂起的调用", True, time.time())
            time.sleep(1.5)          # 远超 0.3s 硬截止
            self.assertLess(time.time() - t0, 3)
            self.assertIsNone(wa.consume_voice_command())
        finally:
            wa._voice_intent_cfg = orig_cfg


class TestVoiceJevJudge(unittest.TestCase):
    """内置 jev 判别链路（monkeypatch jev_judge / call_llm，不加载真实模型）。"""

    def setUp(self):
        wa.consume_voice_command()
        self._orig_llm = wa.call_llm
        self._orig_cfg = wa.load_config
        self._orig_judge = wa.jev_judge
        self.addCleanup(setattr, wa, "call_llm", self._orig_llm)
        self.addCleanup(setattr, wa, "load_config", self._orig_cfg)
        self.addCleanup(setattr, wa, "jev_judge", self._orig_judge)

    def _cfg(self, **vi):
        base = {"base_url": "http://127.0.0.1:9", "model": "m",
                "voice_intent": {"judge": "jev", "enabled": True, "timeout_s": 10}}
        base["voice_intent"].update(vi)
        return base

    def _wait_cmd(self, timeout=3.0):
        t0 = time.time()
        while time.time() - t0 < timeout:
            item = wa.consume_voice_command()
            if item:
                return item
            time.sleep(0.02)
        return None

    def test_related_then_corrected(self):
        """jev 判相关 → 走指令 LLM 纠错 → 纠错文本进指令槽。"""
        wa.jev_judge = lambda t: (True, 0.80, 0.40)
        f = fake_llm("给维达发一下笔字列表")
        wa.call_llm = f
        wa.load_config = lambda: self._cfg(correct=True)
        wa.push_voice_transcript("s1", "给v达发一下笔字列表", True, time.time())
        item = self._wait_cmd()
        self.assertIsNotNone(item)
        self.assertEqual(item["text"], "给维达发一下笔字列表")
        # 纠错 prompt 含原识别文本
        self.assertIn("给v达发一下笔字列表", f.calls[0][0]["content"])

    def test_unrelated_dropped_without_llm(self):
        """jev 判不相关 → 直接丢弃，不碰 LLM。"""
        wa.jev_judge = lambda t: (False, 0.40, 0.70)
        f = fake_llm("不应被调用")
        wa.call_llm = f
        wa.load_config = lambda: self._cfg(correct=True)
        wa.push_voice_transcript("s1", "今天天气不错", True, time.time())
        time.sleep(0.5)
        self.assertEqual(f.calls, [])
        self.assertIsNone(wa.consume_voice_command())

    def test_no_correct_uses_raw(self):
        """correct=False → 相关后原文直接进指令槽，不调 LLM。"""
        wa.jev_judge = lambda t: (True, 0.80, 0.40)
        f = fake_llm("不应被调用")
        wa.call_llm = f
        wa.load_config = lambda: self._cfg(correct=False)
        wa.push_voice_transcript("s1", "给维达发一下笔字列表", True, time.time())
        item = self._wait_cmd()
        self.assertIsNotNone(item)
        self.assertEqual(item["text"], "给维达发一下笔字列表")
        self.assertEqual(f.calls, [])

    def test_jev_unavailable_falls_back_llm(self):
        """jev 模型缺失（返回 None）→ 回退 llm 判别（旧行为）。"""
        wa.jev_judge = lambda t: None
        wa.call_llm = fake_llm('{"related": true, "text": "给维达发一个文件"}')
        wa.load_config = lambda: self._cfg()   # judge=jev，但 jev 不可用
        wa.push_voice_transcript("s1", "对v的发一个文件", True, time.time())
        item = self._wait_cmd()
        self.assertIsNotNone(item)
        self.assertEqual(item["text"], "给维达发一个文件")

    def test_correct_failure_uses_raw(self):
        """纠错 LLM 调用失败 → 原文兜底进指令槽。"""
        def boom(cfg, messages, **kw):
            raise RuntimeError("llm down")
        wa.jev_judge = lambda t: (True, 0.80, 0.40)
        wa.call_llm = boom
        wa.load_config = lambda: self._cfg(correct=True)
        wa.push_voice_transcript("s1", "给维达发一下笔字列表", True, time.time())
        item = self._wait_cmd()
        self.assertIsNotNone(item)
        self.assertEqual(item["text"], "给维达发一下笔字列表")


class TestVoiceCommandEndpoint(unittest.TestCase):
    """GET /api/voice/command：consume-on-read（取出即清除）。"""

    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), wa.Handler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def _get(self):
        with urllib.request.urlopen(
                f"http://127.0.0.1:{self.port}/api/voice/command", timeout=5) as r:
            return json.load(r)

    def test_consume_on_read(self):
        wa.set_voice_command("给建辉发消息", 123.0)
        body = self._get()
        self.assertEqual(body["item"]["text"], "给建辉发消息")
        body2 = self._get()
        self.assertIsNone(body2["item"])

    def test_response_carries_omv(self):
        """GET /api/voice/command 附带 omv 字段，Dashboard 据以停用/恢复按住听筒。"""
        wa._omv_off()
        self.assertFalse(self._get()["omv"])
        wa._omv_touch()
        self.assertTrue(self._get()["omv"])
        wa._omv_off()


class TestOmvPresence(unittest.TestCase):
    """POST /api/voice/presence：心跳续命 / 显式下线 / TTL 过期；GET 供 Swift 查询。"""

    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), wa.Handler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        wa._omv_off()   # 模块级状态，用例间隔离

    def _post(self, payload):
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/api/voice/presence",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=5) as r:
            return json.load(r)

    def _get(self):
        with urllib.request.urlopen(
                f"http://127.0.0.1:{self.port}/api/voice/presence", timeout=5) as r:
            return json.load(r)

    def test_heartbeat_on_then_off(self):
        self.assertFalse(wa.omv_active())
        self._post({"on": True})
        self.assertTrue(wa.omv_active())
        self.assertTrue(self._get()["on"])
        self._post({"on": False})          # 显式下线（OhMyVoice 暂停听写/退出）
        self.assertFalse(wa.omv_active())
        self.assertFalse(self._get()["on"])

    def test_ttl_expiry(self):
        """心跳停 15s（崩溃）自动视为下线，恢复按住听筒。"""
        wa._omv_touch()
        self.assertTrue(wa.omv_active())
        orig = wa._VOICE_OMV_LAST
        try:
            wa._VOICE_OMV_LAST = time.time() - wa._VOICE_OMV_TTL_S - 1
            self.assertFalse(wa.omv_active())
        finally:
            wa._VOICE_OMV_LAST = orig


if __name__ == "__main__":
    unittest.main()
