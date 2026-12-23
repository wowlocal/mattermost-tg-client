from __future__ import annotations

import asyncio
import json
import sys
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch, Mock

sys.path.insert(0, str(Path(__file__).parent.parent))
from relay_browser import chat_delivery, ratings, widgets, widget_templates


class LongPostTests(unittest.TestCase):
    def post(self, **args):
        seen = []

        def send(method, url, token, body, **kwargs):
            self.assertTrue(url.endswith("/v2/widgets"))
            seen.append(body)
            return 201, {"post_id": "p" * 26, "update_at": 1}

        with patch.object(widgets, "_context", return_value=(("https://mm.example", "tok", "u"*26, "c"*26), None)), \
                patch.object(widgets, "_request", send):
            return json.loads(widgets.relay_widget_post(dict(args, snapshot=False, _report=False))), seen

    def test_long_markdown_and_rating_in_one_message(self):
        md = "    indented\n\n**Full abstract**\n\n" + ("Русский текст.\n" * 245) + "\n*End*"
        result, calls = self.post(markdown=md, rating={"id": "article-1", "suggested": 7})
        self.assertTrue(result["ok"], result)
        self.assertEqual(len(calls), 1)
        body, = calls
        self.assertEqual(body["message"], md)
        self.assertTrue(body["caption_above"])
        self.assertNotIn("Русский текст", body["html"])
        self.assertLess(len(body["chat_data"].encode()), 1024)
        self.assertEqual(ratings.state_of(body)["suggested"], 7)
        self.assertNotIn("score", ratings.state_of(body))

    def test_custom_widget_markdown_and_legacy_caption(self):
        body = "**The complete text**\n\n" + ("- Line\n" * 611)
        for args, expected, above in (({"markdown": body}, body, True),
                                      ({"caption": "Short"}, "Short", False),
                                      ({"caption": "Heading", "markdown": body}, "Heading\n\n" + body, True)):
            result, calls = self.post(html="<b>Choices</b>", **args)
            self.assertTrue(result["ok"], result)
            self.assertEqual(calls[0]["message"], expected)
            self.assertEqual(bool(calls[0].get("caption_above")), above)
        for invalid in ("", " " * 3, "a" * 16384, "x\x00", True):
            out, calls = self.post(html="<b>ok</b>", markdown=invalid)
            self.assertFalse(out["ok"])
            self.assertFalse(calls)

    def test_document_is_part_of_deduplication(self):
        built = {"caption":"A", "html":"<b>ok</b>"}
        self.assertNotEqual(widget_templates._card_key("list",built,{"markdown":"one"}),
                            widget_templates._card_key("list",built,{"markdown":"two"}))


class RatingTests(unittest.TestCase):
    def setUp(self):
        self.body = ratings.prepare({"id":"x-1","suggested":3,"lang":"ru"},"owner")
        self.body["update_at"] = 20
        self.call = {"post_id":"p"*26,"data":"rate:10","widget":self.body,
                     "_deadline":time.monotonic()+10,"from":{"id":"owner"}}
        self.worker = Mock()
        self.worker._write_widget_state.return_value = "ok"

    def save(self):
        return ratings.save(self.worker, self.call, ratings.state_of(self.call["widget"]))

    def test_exactly_once_and_correction(self):
        self.assertEqual(self.save(), ('{"score":10}', None, True))
        self.assertEqual(self.save(), ('{"score":10}', None, False))
        self.call["data"] = "rate:2"
        self.assertEqual(self.save(), (None,"already_answered",False))
        self.assertEqual(self.worker._write_widget_state.call_count,1)
        self.assertEqual(ratings.state_of(self.body)["score"],10)

    def test_no_write_on_failure_or_different_person(self):
        self.call["from"]["id"]="other"
        self.assertEqual(self.save(),(None,"not_allowed",False))
        self.call["from"]["id"]="owner"
        for value in ("rate:0","rate:11","rate:8\n","rate:09","comment"):
            self.call["data"]=value
            self.assertEqual(self.save(),(None,"not_allowed",False))
        self.assertFalse(self.worker._write_widget_state.called)
        self.call["data"]="rate:7"
        self.worker._write_widget_state.return_value="no_time"
        self.assertEqual(self.save(),(None,"no_time",False))
        self.assertNotIn("score",ratings.state_of(self.body))

    def test_retry_uses_the_same_item_and_preserves_a_newer_vote(self):
        self.worker._write_widget_state.return_value="stale"
        new=dict(ratings.state_of(self.body),score=9)
        self.worker._read_widget_post.return_value={"update_at":21,"chat_data":json.dumps(new)}
        self.assertEqual(self.save(), (None,"already_answered",False))
        self.assertEqual(self.worker._write_widget_state.call_count,1)


class DeliveryTests(unittest.TestCase):
    def test_internal_markers_and_quotes(self):
        m={"_interim_send":True}
        self.assertTrue(chat_delivery.suppress("↪ Текущий запуск перенаправлен (итерация 2/150). Скорректирую работу с учётом вашей правки."))
        self.assertEqual(chat_delivery.transform(platform="mattermost", response_text="[internal. [SILENT].]"),"[SILENT]")
        self.assertIsNone(chat_delivery.transform(platform="local", response_text="[internal. [SILENT].]"))
        self.assertTrue(chat_delivery.suppress("[Служебное. [SILENT].]"))
        self.assertTrue(chat_delivery.suppress("💾 Self-improvement review: Skill 'demo' patched", m))
        self.assertTrue(chat_delivery.suppress("↪ Redirected current run (iteration 2/150). I'll adjust using your correction."))
        for text in ("why [SILENT]?", "Use [SILENT]","quoted: [SILENT]", "    ", "[How do I use [SILENT]?]",
                     "💾 Self-improvement review: quoted by a person", "Example \x60[SILENT]\x60"):
            self.assertFalse(chat_delivery.suppress(text))

    def test_scoped_delivery_and_restore(self):
        class Adapter:
            platform="mattermost"
            _owner_profile="v-test"
            async def send(self,chat_id,content,*args,**kwargs): return content
            async def edit_message(self,chat_id,message_id,content,*,finalize=False): return "sent:" + content
        previous=Adapter.send
        edit=Adapter.edit_message
        remove=[]
        ctx=SimpleNamespace(profile_name="v-test",on_unload=remove.append)
        import types
        fake=types.ModuleType("test_mattermost.adapter")
        fake.MattermostAdapter=Adapter
        with patch.dict(sys.modules,{"test_mattermost.adapter":fake}):
            chat_delivery.register(ctx)
            self.assertIsNot(Adapter.send,previous)
        chat_delivery.attach_class(Adapter)
        a=Adapter()
        chat_delivery.attach(a)
        chat_delivery.attach(a)
        try:
            self.assertEqual(asyncio.run(a.send("test","[note [SILENT].]")),"")
            self.assertEqual(asyncio.run(a.send("test","Score saved")),"Score saved")
            self.assertEqual(asyncio.run(a.edit_message("test","p","[internal. [SILENT].]",finalize=True)),"")
            self.assertEqual(asyncio.run(a.edit_message("test","p","Thanks")),"sent:Thanks")
            a._owner_profile="other"
            self.assertEqual(asyncio.run(a.send("test","[SILENT]")),"[SILENT]")
        finally:
            remove.pop()()
        self.assertIs(Adapter.send,previous)
        self.assertIs(Adapter.edit_message,edit)
