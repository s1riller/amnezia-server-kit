"""Тесты bot.py без Docker и Telegram: файлы контейнера AmneziaWG подменяются словарём в памяти.

Запуск (Linux, из корня репозитория):  python3 -m unittest discover -s tests -v
"""
import base64
import importlib.util
import ipaddress
import json
import os
import shutil
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True   # не оставлять src/__pycache__
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_tmp_cfg_dir = tempfile.mkdtemp(prefix="vpnbot-test-")
os.environ["VPN_BOT_CONFIG"] = os.path.join(_tmp_cfg_dir, "config.json")
with open(os.environ["VPN_BOT_CONFIG"], "w", encoding="utf-8") as f:
    json.dump({"token": "", "admins": [1], "setup_code": "x"}, f)

_spec = importlib.util.spec_from_file_location("bot", os.path.join(ROOT, "src", "bot.py"))
bot = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(bot)

SERVER_CONF = """[Interface]
PrivateKey = c2VydmVyLXByaXZhdGUta2V5LXNlcnZlci1wcml2YXQ=
Address = 10.8.1.0/24
ListenPort = 51820
Jc = 4
Jmin = 10
Jmax = 50
S1 = 58
S2 = 106
H1 = 1111
H2 = 2222
H3 = 3333
H4 = 4444
PostUp = iptables -A FORWARD -i awg0 -j ACCEPT

[Peer]
PublicKey = AAAA
PresharedKey = PSK
AllowedIPs = 10.8.1.1/32

[Peer]
PublicKey = BBBB
PresharedKey = PSK
AllowedIPs = 10.8.1.3/32
"""


class FakeAwg(unittest.TestCase):
    """Общая подготовка: «контейнер» в памяти, временные каталоги вместо /var/lib/vpn-bot."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="vpnbot-")
        self.fs = {
            bot.AWG_CONF: SERVER_CONF,
            bot.AWG_TABLE: json.dumps([
                {"clientId": "AAAA", "userData": {"clientName": "Мама", "allowed_ips": "10.8.1.1/32"}},
                {"clientId": "BBBB", "userData": {"clientName": "Папа", "allowed_ips": "10.8.1.3/32"}}]),
            bot.AWG_PSK: "PSK\n",
            bot.AWG_SERVER_PUB: "SERVERPUB\n",
        }
        self.awg_cmds = []
        self.keys = iter([("PRIV1", "NEW1"), ("PRIV2", "NEW2")])
        self._saved = {}
        self.patch("read_file", self.fake_read)
        self.patch("write_file", self.fake_write)
        self.patch("dexec", self.fake_dexec)
        self.patch("container_pid", lambda: 0)   # не дёргать реальный docker в тестах
        self.patch("gen_keys", lambda: next(self.keys))
        self.patch("server_ip", lambda: "203.0.113.5")
        self.patch("CLIENTS_DIR", os.path.join(self.tmp, "clients"))
        self.patch("BACKUP_DIR", os.path.join(self.tmp, "backup"))
        self.patch("BLOCKED_FILE", os.path.join(self.tmp, "blocked-ips.txt"))
        self.patch("AG_STATE", os.path.join(self.tmp, "adguard-clients.json"))
        self.patch("AG_LOCK", os.path.join(self.tmp, "adguard.lock"))
        self.patch("KIT_OPTIONS", os.path.join(self.tmp, "options"))
        self.patch("TRAFFIC_PATH", os.path.join(self.tmp, "traffic.json"))
        bot.CFG.pop("blocked", None)
        bot.CFG.pop("share_mute", None)
        bot.CFG.pop("clients", None)
        bot.CFG.pop("requests", None)
        bot.CFG.pop("tariffs", None)
        bot.CFG.pop("payments", None)
        bot.CFG.pop("xray", None)

    def tearDown(self):
        for k, v in self._saved.items():
            setattr(bot, k, v)
        shutil.rmtree(self.tmp, ignore_errors=True)

    def patch(self, name, value):
        self._saved.setdefault(name, getattr(bot, name))
        setattr(bot, name, value)

    def fake_read(self, path):
        if path not in self.fs:
            raise RuntimeError("нет файла " + path)
        return self.fs[path]

    def fake_write(self, path, content):
        self.fs[path] = content

    def fake_dexec(self, *args, inp=None, timeout=30):
        self.awg_cmds.append(args)
        return 0, "", ""

    def peers(self):
        return {p["PublicKey"]: p for p in bot.awg_conf()[2]}


class ParseTest(FakeAwg):
    def test_awg_conf(self):
        _, iface, peers = bot.awg_conf()
        self.assertEqual(dict(iface)["ListenPort"], "51820")
        self.assertEqual([p["PublicKey"] for p in peers], ["AAAA", "BBBB"])
        self.assertEqual(bot.peer_ip(peers[1]), "10.8.1.3")

    def test_split_blocks_roundtrip(self):
        self.assertEqual("".join(bot.split_blocks(SERVER_CONF)), SERVER_CONF)

    def test_block_items_skips_comments(self):
        items = bot.block_items("[Peer]\n# comment = no\nPublicKey = X=\n\nAllowedIPs = 10.0.0.2/32\n")
        self.assertEqual(items, [("PublicKey", "X="), ("AllowedIPs", "10.0.0.2/32")])


class ClientOpsTest(FakeAwg):
    def test_create_takes_first_free_ip(self):
        r = bot.create_client("Сын")
        self.assertEqual(r["ip"], "10.8.1.2")             # .0 — сервер, .1 и .3 заняты
        self.assertEqual(self.peers()["NEW1"]["AllowedIPs"], "10.8.1.2/32")
        table = json.loads(self.fs[bot.AWG_TABLE])
        self.assertEqual(table[-1]["clientId"], "NEW1")
        self.assertEqual(table[-1]["userData"]["clientName"], "Сын")
        self.assertIn(("awg", "set", "awg0", "peer", "NEW1", "preshared-key", bot.AWG_PSK,
                       "allowed-ips", "10.8.1.2/32"), self.awg_cmds)
        self.assertTrue(os.path.exists(bot.conf_path("NEW1")))
        self.assertTrue(os.listdir(bot.BACKUP_DIR), "перед изменением должна быть резервная копия")

    def test_create_second_client_gets_next_ip(self):
        bot.create_client("A")
        self.assertEqual(bot.create_client("B")["ip"], "10.8.1.4")

    def test_create_fails_when_subnet_full(self):
        self.fs[bot.AWG_CONF] = SERVER_CONF.replace("Address = 10.8.1.0/24", "Address = 10.8.1.0/30") \
            .replace("10.8.1.3/32", "10.8.1.2/32")
        with self.assertRaises(RuntimeError):
            bot.create_client("X")

    def test_rekey_changes_only_target_peer(self):
        r = bot.rekey_client("AAAA")
        peers = self.peers()
        self.assertNotIn("AAAA", peers)
        self.assertEqual(peers["NEW1"]["AllowedIPs"], "10.8.1.1/32")
        self.assertEqual(peers["BBBB"]["AllowedIPs"], "10.8.1.3/32")
        self.assertEqual(r["ip"], "10.8.1.1")
        ids = [t["clientId"] for t in json.loads(self.fs[bot.AWG_TABLE])]
        self.assertEqual(ids, ["NEW1", "BBBB"])
        self.assertIn(("awg", "set", "awg0", "peer", "AAAA", "remove"), self.awg_cmds)

    def test_rekey_blocked_client_stays_blocked(self):
        bot.CFG["blocked"] = ["AAAA"]
        bot.rekey_client("AAAA")
        self.assertEqual(bot.CFG["blocked"], ["NEW1"])
        self.assertFalse(any(c[:5] == ("awg", "set", "awg0", "peer", "NEW1") for c in self.awg_cmds),
                         "отключённый клиент не должен попасть в живой интерфейс")

    def test_delete_removes_only_target(self):
        bot.delete_client("AAAA")
        self.assertEqual(list(self.peers()), ["BBBB"])
        self.assertEqual([t["clientId"] for t in json.loads(self.fs[bot.AWG_TABLE])], ["BBBB"])

    def test_delete_unknown_raises(self):
        with self.assertRaises(RuntimeError):
            bot.delete_client("ZZZZ")

    def test_rekey_carries_expiry_limit_and_traffic(self):
        bot.CFG.setdefault("clients", {})["AAAA"] = {"expires": "2030-01-01", "limit_gb": 50}
        bot.save_traffic({"AAAA": {"month": bot.cur_month(), "rx": 100, "tx": 200,
                                   "last_rx": 100, "last_tx": 200}})
        bot.rekey_client("AAAA")
        self.assertNotIn("AAAA", bot.CFG["clients"])
        self.assertEqual(bot.CFG["clients"]["NEW1"]["limit_gb"], 50)
        tr = bot.load_traffic()
        self.assertNotIn("AAAA", tr)
        self.assertEqual(tr["NEW1"]["rx"], 100)

    def test_delete_clears_client_data_and_traffic(self):
        bot.CFG.setdefault("clients", {})["AAAA"] = {"limit_gb": 10}
        bot.save_traffic({"AAAA": {"month": bot.cur_month(), "rx": 1, "tx": 2,
                                   "last_rx": 1, "last_tx": 2}})
        bot.delete_client("AAAA")
        self.assertNotIn("AAAA", bot.CFG.get("clients", {}))
        self.assertNotIn("AAAA", bot.load_traffic())


class RequestsTest(FakeAwg):
    def setUp(self):
        super().setUp()
        self.patch("ag_sync", lambda: None)
        self.sent = []
        self.patch("send", lambda *a, **k: self.sent.append(a))
        self.patch("send_file", lambda *a, **k: None)
        self.patch("send_photo", lambda *a, **k: None)
        bot.CFG.pop("requests", None)

    def test_add_request_antispam(self):
        self.assertTrue(bot.add_request(555, "Bob", "bob"))     # первая — принята
        self.assertFalse(bot.add_request(555, "Bob", "bob"))    # свежая — админа не спамим
        self.assertIn("555", bot.CFG["requests"])

    def test_client_owned_by(self):
        bot.set_cdata("AAAA", owner=777)
        c = bot.client_owned_by(777)
        self.assertIsNotNone(c)
        self.assertEqual(c["pub"], "AAAA")
        self.assertIsNone(bot.client_owned_by(888))

    def test_do_approve_creates_owned_client_with_limits(self):
        bot.CFG.setdefault("requests", {})["999"] = {"name": "Alice", "username": "alice", "ts": 0}
        name, ip = bot.do_approve(999, 30, 50)
        self.assertEqual(name, "Alice")
        c = bot.client_owned_by(999)
        self.assertIsNotNone(c)
        cd = bot.cdata(c["pub"])
        self.assertEqual(cd["owner"], 999)
        self.assertEqual(cd["limit_gb"], 50)
        self.assertGreater(cd["expires"], bot.today_str())
        self.assertNotIn("999", bot.CFG.get("requests", {}))   # заявка снята

    def test_do_approve_unlimited(self):
        bot.CFG.setdefault("requests", {})["1000"] = {"name": "Bob", "username": "", "ts": 0}
        bot.do_approve(1000, 0, 0)
        cd = bot.cdata(bot.client_owned_by(1000)["pub"])
        self.assertNotIn("expires", cd)
        self.assertNotIn("limit_gb", cd)

    def test_backup_pass_view_and_set(self):
        bot.CFG.pop("backup_pass", None)
        p1, new = bot.backup_passphrase()           # создаётся при первом обращении
        self.assertTrue(new and p1)
        p2, new2 = bot.backup_passphrase()          # повторно — тот же, не новый
        self.assertEqual(p1, p2)
        self.assertFalse(new2)
        self.assertEqual(bot.set_backup_pass("my-secret-123"), "my-secret-123")
        self.assertEqual(bot.CFG["backup_pass"], "my-secret-123")
        gen = bot.set_backup_pass("")               # пустой -> случайный
        self.assertTrue(gen and gen != "my-secret-123")
        bot.CFG.pop("backup_pass", None)


class PaymentsTest(FakeAwg):
    def setUp(self):
        super().setUp()
        for fn in ("ag_sync", "send", "send_file", "send_photo", "notify_admins"):
            self.patch(fn, (lambda *a, **k: None))

    def test_tariffs_seeded(self):
        ts = bot.tariffs()
        self.assertTrue(ts and all("id" in t and "stars" in t for t in ts))
        self.assertIsNotNone(bot.tariff_by_id(ts[0]["id"]))
        self.assertTrue(bot.tariffs_enabled())

    def test_purchase_new_user_creates_client(self):
        t = {"id": "x", "label": "30д", "stars": 100, "days": 30, "gb": 50, "on": True}
        bot.apply_purchase(999, t, charge_id="ch1", stars=100)
        c = bot.client_owned_by(999)
        self.assertIsNotNone(c)
        cd = bot.cdata(c["pub"])
        self.assertEqual(cd["owner"], 999)
        self.assertEqual(cd["limit_gb"], 50)
        self.assertGreater(cd["expires"], bot.today_str())
        pay = bot.CFG["payments"][-1]
        self.assertEqual((pay["charge_id"], pay["uid"], pay["stars"]), ("ch1", 999, 100))

    def test_purchase_existing_extends_and_unlimited(self):
        bot.set_cdata("AAAA", owner=777, expires="2030-01-01")
        t = {"id": "x", "label": "+30", "stars": 50, "days": 30, "gb": 0, "on": True}
        bot.apply_purchase(777, t, charge_id="ch2", stars=50)
        cd = bot.cdata("AAAA")
        self.assertEqual(cd["expires"], "2030-01-31")   # +30 дней от текущего срока
        self.assertNotIn("limit_gb", cd)                # gb=0 -> без лимита

    def test_send_invoice_subscription_period(self):
        captured = {}

        def faketg(method, params):
            captured[method] = params
            return {"ok": True}

        self.patch("tg", faketg)
        bot.send_invoice(123, {"id": "s", "label": "Мес", "stars": 100, "days": 30, "gb": 0, "sub": True})
        self.assertEqual(captured["sendInvoice"]["subscription_period"], bot.SUB_PERIOD)
        captured.clear()
        bot.send_invoice(123, {"id": "o", "label": "раз", "stars": 100, "days": 30, "gb": 0})
        self.assertNotIn("subscription_period", captured["sendInvoice"])

    def test_subscription_purchase_and_renewal(self):
        bot.set_cdata("AAAA", owner=777, expires="2030-01-01")
        t = {"id": "s", "label": "Подписка", "stars": 100, "days": 30, "gb": 0, "on": True, "sub": True}
        bot.apply_purchase(777, t, charge_id="ch_sub", stars=100, sub_until=4102444800)
        cd = bot.cdata("AAAA")
        self.assertEqual(cd["sub"]["charge_id"], "ch_sub")
        self.assertEqual(cd["sub"]["until"], 4102444800)
        self.assertTrue(bot.CFG["payments"][-1]["sub"])
        bot.apply_purchase(777, t, charge_id="ch_sub2", stars=100, sub_until=4105123200, renewal=True)
        self.assertEqual(bot.cdata("AAAA")["expires"], "2030-03-02")   # ещё +30 дней
        self.assertEqual(bot.cdata("AAAA")["sub"]["charge_id"], "ch_sub2")

    def test_handle_payment_recurring_sets_sub(self):
        bot.set_cdata("AAAA", owner=777)
        tid = bot.tariffs()[0]["id"]
        sp = {"invoice_payload": "buy:%s" % tid, "telegram_payment_charge_id": "chR",
              "total_amount": 100, "is_recurring": True, "is_first_recurring": True,
              "subscription_expiration_date": 4102444800}
        bot.handle_payment(777, sp)
        self.assertEqual(bot.cdata("AAAA")["sub"]["charge_id"], "chR")

    def test_cancel_subscription(self):
        bot.set_cdata("AAAA", owner=777, sub={"charge_id": "ch", "until": 4102444800})
        self.patch("tg", lambda m, p: {"ok": True})
        msg = bot.cancel_subscription(777)
        self.assertIn("отменена", msg)
        self.assertTrue(bot.cdata("AAAA")["sub"]["canceled"])

    def test_purchase_xray_creates_xray_client(self):
        bot.CFG["xray"] = {"privkey": "PK", "pubkey": "PB", "sid": "sid", "port": 443}
        for fn in ("xray_write_config", "xray_restart", "give_xray", "give_sub"):
            self.patch(fn, lambda *a, **k: None)
        t = {"id": "x", "label": "XR", "stars": 100, "days": 30, "gb": 0, "on": True}
        bot.apply_purchase(1234, t, charge_id="chx", stars=100, proto="xray")
        c = bot.client_owned_by(1234)
        self.assertIsNotNone(c)
        self.assertEqual(c["proto"], "xray")
        self.assertEqual(bot.cdata(c["pub"]).get("expires") > bot.today_str(), True)
        bot.CFG.pop("xray", None)


class AutoBackupTest(FakeAwg):
    def setUp(self):
        super().setUp()
        self._files, self._msgs = [], []
        self.patch("send_file", lambda chat, fname, data, caption=None, ctype=None: self._files.append(chat))
        self.patch("send", lambda chat, text, kb=None: self._msgs.append(text))
        self.patch("make_backup", lambda: ("bk.enc", b"x", "PW123", True))

    def test_sends_to_all_admins_with_new_pw(self):
        bot.auto_backup()
        self.assertEqual(sorted(self._files), sorted(bot.ADMINS))
        self.assertTrue(any("PW123" in m for m in self._msgs))

    def test_no_pw_when_not_new(self):
        self.patch("make_backup", lambda: ("bk.enc", b"x", "PW123", False))
        bot.auto_backup()
        self.assertFalse(any("PW123" in m for m in self._msgs))


class XrayTest(FakeAwg):
    def test_vless_url(self):
        bot.CFG["xray"] = {"privkey": "PK", "pubkey": "PUBKEY", "sid": "abcd1234",
                           "port": 443, "sni": "www.microsoft.com"}
        bot.set_cdata("AAAA", xray_uuid="11111111-2222-3333-4444-555555555555")
        url = bot.vless_url("AAAA")
        self.assertTrue(url.startswith(
            "vless://11111111-2222-3333-4444-555555555555@203.0.113.5:443?"))
        for frag in ("encryption=none", "security=reality", "flow=xtls-rprx-vision",
                     "pbk=PUBKEY", "sid=abcd1234", "sni=www.microsoft.com", "type=tcp"):
            self.assertIn(frag, url)

    def test_xray_installed_flag(self):
        self.assertFalse(bot.xray_installed())
        bot.CFG["xray"] = {"privkey": "PK"}
        self.assertTrue(bot.xray_installed())
        self.assertEqual(bot.xray_sni(), "www.microsoft.com")   # дефолт, если sni не задан

    def test_build_config_has_stats_and_email(self):
        bot.CFG["xray"] = {"privkey": "PK", "pubkey": "PB", "sid": "sid", "port": 443}
        bot.set_cdata("AAAA", xray_uuid="11111111-2222-3333-4444-555555555555")
        conf = bot.xray_build_config()
        self.assertIn("stats", conf)
        self.assertEqual(conf["api"]["services"], ["StatsService"])
        self.assertTrue(conf["policy"]["levels"]["0"]["statsUserUplink"])
        self.assertEqual(conf["dns"]["servers"][0], bot.ADGUARD_IP)      # DNS в AdGuard (блок рекламы)
        self.assertEqual(conf["outbounds"][0]["settings"]["domainStrategy"], "UseIPv4")
        vless = conf["inbounds"][0]
        self.assertEqual(vless["settings"]["clients"][0]["email"], "AAAA")
        api_in = [i for i in conf["inbounds"] if i.get("tag") == "api"]
        self.assertEqual(api_in[0]["port"], bot.XRAY_API_PORT)

    def test_xray_stats_parse(self):
        sample = json.dumps({"stat": [
            {"name": "user>>>AAAA>>>traffic>>>uplink", "value": "100"},
            {"name": "user>>>AAAA>>>traffic>>>downlink", "value": "250"},
            {"name": "inbound>>>api>>>traffic>>>uplink", "value": "5"}]})
        orig = bot.run
        bot.run = lambda cmd, **k: (0, sample, "") if "statsquery" in cmd else (0, "", "")
        try:
            st = bot.xray_stats()
        finally:
            bot.run = orig
        self.assertEqual(st["AAAA"], {"up": 100, "down": 250})

    def test_xray_only_client_lifecycle(self):
        bot.CFG["xray"] = {"privkey": "PK", "pubkey": "PB", "sid": "sid", "port": 443}
        self.patch("xray_write_config", lambda: None)
        self.patch("xray_restart", lambda: None)
        key = bot.create_xray_client("Лера")
        self.assertEqual(bot.client_proto(key), "xray")
        self.assertEqual(bot.cdata(key)["xray_uuid"], key)
        cl = next((c for c in bot.get_clients() if c["pub"] == key), None)
        self.assertIsNotNone(cl)
        self.assertEqual(cl["proto"], "xray")
        bot.CFG.setdefault("blocked", []).append(key)        # блок исключает из конфига XRay
        emails = [x["email"] for x in bot.xray_build_config()["inbounds"][0]["settings"]["clients"]]
        self.assertNotIn(key, emails)
        bot.CFG["blocked"].remove(key)
        bot.delete_client(key)                                # удаление убирает из реестра
        self.assertIsNone(bot.cdata(key).get("proto"))

    def test_rekey_xray_changes_uuid(self):
        bot.CFG["xray"] = {"privkey": "PK", "pubkey": "PB", "sid": "sid", "port": 443}
        self.patch("xray_write_config", lambda: None)
        self.patch("xray_restart", lambda: None)
        key = bot.create_xray_client("X")
        old = bot.cdata(key)["xray_uuid"]
        new = bot.rekey_xray(key)
        self.assertNotEqual(new, old)
        self.assertEqual(bot.cdata(key)["xray_uuid"], new)

    def test_harvest_xray_dns(self):
        self.patch("XRAY_DNS_PATH", os.path.join(self.tmp, "xray_dns.json"))
        bot._xray_dns = None
        bot._xray_dns_since = 0
        logtext = "\n".join([
            "2026/12/04 05:20:43 from 1.2.3.4:5 accepted tcp:www.google.com:443 email: EEE",
            "2026/12/04 05:20:44 from 1.2.3.4:6 accepted tcp:ads.example:443 email: EEE"])
        orig = bot.run
        bot.run = lambda cmd, **k: (0, logtext, "") if "logs" in cmd else (0, "", "")
        try:
            bot.harvest_xray_dns()
            hosts = [h for ts, h in bot._xray_dns_load().get("EEE", [])]
        finally:
            bot.run = orig
            bot._xray_dns = None
        self.assertIn("www.google.com", hosts)
        self.assertIn("ads.example", hosts)

    def test_xray_requests_parse(self):
        logtext = "\n".join([
            "2026/12/04 05:20:43 from 94.25.173.84:15674 accepted tcp:www.gstatic.com:443 email: AAAA",
            "2026/12/04 05:20:46 from 94.25.173.84:59999 accepted tcp:149.154.167.51:5222 email: AAAA",
            "2026/12/04 05:20:47 from 94.25.173.84:2654 accepted tcp:www.google.com:443 email: AAAA",
            "2026/12/04 05:20:48 from 94.25.173.84:111 accepted tcp:www.google.com:443 email: AAAA",
            "2026/12/04 05:20:49 from 1.2.3.4:5 accepted tcp:other.com:443 email: BBBB"])
        orig = bot.run
        bot.run = lambda cmd, **k: (0, logtext, "") if "logs" in cmd else (0, "", "")
        try:
            items = bot.xray_requests("AAAA")
        finally:
            bot.run = orig
        hosts = dict(items)
        self.assertEqual(hosts.get("www.google.com"), 2)
        self.assertIn("www.gstatic.com", hosts)
        self.assertIn("149.154.167.51", hosts)
        self.assertNotIn("other.com", hosts)      # чужой email отфильтрован


class SubTest(FakeAwg):
    def tearDown(self):
        for k in ("sub_enabled", "sub_host", "xray"):
            bot.CFG.pop(k, None)
        super().tearDown()

    def test_token_roundtrip(self):
        t1 = bot.sub_token("AAAA")
        self.assertTrue(t1)
        self.assertEqual(bot.sub_token("AAAA"), t1)            # стабилен
        self.assertEqual(bot.client_by_sub_token(t1), "AAAA")
        self.assertIsNone(bot.client_by_sub_token("nope"))

    def test_sub_url_format(self):
        bot.CFG["sub_host"] = "vpn.example.com"
        self.assertTrue(bot.sub_url("AAAA").startswith(
            "http://vpn.example.com:%d/sub/" % bot.SUB_PORT))

    def test_payload_empty_without_xray(self):
        body, _ = bot.sub_payload("AAAA")
        self.assertIsNone(body)

    def test_payload_with_xray(self):
        bot.CFG["xray"] = {"privkey": "PK", "pubkey": "PUBKEY", "sid": "abcd1234",
                           "port": 443, "sni": "www.microsoft.com"}
        bot.set_cdata("AAAA", xray_uuid="11111111-2222-3333-4444-555555555555",
                      limit_gb=10, expires="2030-01-10")
        body, headers = bot.sub_payload("AAAA")
        self.assertIsNotNone(body)
        decoded = base64.b64decode(body).decode()
        self.assertIn("vless://", decoded)
        self.assertIn("security=reality", decoded)
        self.assertIn("download=0", headers["Subscription-Userinfo"])
        self.assertIn("total=%d" % (10 * bot.GB), headers["Subscription-Userinfo"])
        self.assertIn("Profile-Title", headers)

    def test_client_app_label(self):
        self.assertEqual(bot.client_app_label("Happ/1.2.3 (iPhone)"), "Happ")
        self.assertEqual(bot.client_app_label("v2rayNG/1.8.5"), "v2rayNG")
        self.assertEqual(bot.client_app_label("Hiddify/2.0"), "Hiddify")
        self.assertEqual(bot.client_app_label(""), "неизвестно")

    def test_sub_record_fetch(self):
        bot.sub_record_fetch("AAAA", "Happ/1.0")
        seen = bot.cdata("AAAA").get("sub_seen")
        self.assertEqual(seen["app"], "Happ")
        self.assertGreater(seen["ts"], 0)

    def test_view_connect_lists_methods(self):
        c = bot.create_client("Тест")
        bot.set_cdata(c["pub"], owner=555, xray_uuid="u")
        bot.CFG["xray"] = {"privkey": "PK", "pubkey": "PB", "sid": "sid", "port": 443}
        bot.CFG["sub_enabled"] = True
        _, kb = bot.view_connect(555)
        cbs = [b["callback_data"] for row in kb for b in row]
        self.assertIn("myconf", cbs)
        self.assertIn("myxray", cbs)
        self.assertIn("mysub", cbs)


class CanaryTest(FakeAwg):
    def setUp(self):
        super().setUp()
        self.patch("ag_sync", lambda: None)

    def test_install_cmd(self):
        bot.CFG["token"] = "TOK123"
        bot.CFG["server_name"] = "Berlin"
        try:
            cmd = bot.canary_install_cmd(777)
        finally:
            bot.CFG.pop("token", None); bot.CFG.pop("server_name", None)
        self.assertIn("install-canary.sh", cmd)
        self.assertIn("--token TOK123", cmd)
        self.assertIn("--chat 777", cmd)
        self.assertIn("--label 'Berlin'", cmd)
        b64 = cmd.split("--conf-b64 ", 1)[1].strip()
        import base64 as _b
        self.assertIn("[Interface]", _b.b64decode(b64).decode())

    def test_canary_client_reused(self):
        bot.ag_sync = lambda: None
        bot.canary_install_cmd(1)                      # создаёт клиента canary
        n1 = sum(1 for c in bot.get_clients() if c["name"] == bot.CANARY_NAME)
        bot.canary_install_cmd(1)                      # повторно — не плодит новых
        n2 = sum(1 for c in bot.get_clients() if c["name"] == bot.CANARY_NAME)
        self.assertEqual(n1, 1)
        self.assertEqual(n2, 1)


class TrafficTest(unittest.TestCase):
    def test_account_delta_normal(self):
        self.assertEqual(bot.account_delta(100, 250), 150)
        self.assertEqual(bot.account_delta(0, 0), 0)

    def test_account_delta_counter_reset(self):
        # счётчик обнулился (перезапуск контейнера): cur < prev -> прирост = cur
        self.assertEqual(bot.account_delta(5000, 30), 30)

    def test_roll_month_first_reading_starts_at_zero(self):
        e = bot.roll_month(None, "2026-11", 1000, 2000)
        self.assertEqual((e["rx"], e["tx"]), (0, 0))
        self.assertEqual((e["last_rx"], e["last_tx"]), (1000, 2000))

    def test_roll_month_accumulates(self):
        e = bot.roll_month(None, "2026-11", 1000, 2000)
        e = bot.roll_month(e, "2026-11", 1500, 2500)
        self.assertEqual((e["rx"], e["tx"]), (500, 500))
        e = bot.roll_month(e, "2026-11", 1600, 2600)
        self.assertEqual((e["rx"], e["tx"]), (600, 600))

    def test_roll_month_handles_reset(self):
        e = {"month": "2026-11", "rx": 500, "tx": 500, "last_rx": 1500, "last_tx": 2500}
        e = bot.roll_month(e, "2026-11", 40, 60)   # контейнер перезапущен, счётчики с нуля
        self.assertEqual((e["rx"], e["tx"]), (540, 560))

    def test_roll_month_new_month_resets(self):
        e = {"month": "2026-11", "rx": 999, "tx": 999, "last_rx": 10, "last_tx": 10}
        e = bot.roll_month(e, "2026-12", 10, 10)
        self.assertEqual((e["rx"], e["tx"]), (0, 0))


class DateTest(unittest.TestCase):
    def test_parse_date_formats(self):
        self.assertEqual(bot.parse_date("2026-12-31"), "2026-12-31")
        self.assertEqual(bot.parse_date("31.12.2026"), "2026-12-31")
        self.assertEqual(bot.parse_date("01.02.27"), "2027-02-01")

    def test_parse_date_relative(self):
        import time as _t
        want = _t.strftime("%Y-%m-%d", _t.localtime(_t.time() + 30 * 86400))
        self.assertEqual(bot.parse_date("+30"), want)

    def test_parse_date_invalid(self):
        for bad in ("завтра", "32.13.2026", "", "-5"):
            with self.assertRaises(ValueError):
                bot.parse_date(bad)


class AccessLogicTest(unittest.TestCase):
    def test_is_expired(self):
        self.assertTrue(bot.is_expired({"expires": "2000-01-01"}))
        self.assertFalse(bot.is_expired({"expires": "2999-01-01"}))
        self.assertFalse(bot.is_expired({}))

    def test_is_over_limit(self):
        self.assertTrue(bot.is_over_limit({"limit_gb": 1}, 2 * bot.GB))
        self.assertFalse(bot.is_over_limit({"limit_gb": 10}, 2 * bot.GB))
        self.assertFalse(bot.is_over_limit({}, 999 * bot.GB))


class TrafficAnalyzerTest(unittest.TestCase):
    def test_entropy_bounds(self):
        self.assertEqual(bot.byte_entropy(b""), 0.0)
        self.assertEqual(bot.byte_entropy(b"\x00" * 100), 0.0)          # один байт — нулевая энтропия
        self.assertAlmostEqual(bot.byte_entropy(bytes(range(256))), 8.0, places=6)  # равномерно — 8
        self.assertLess(bot.byte_entropy(b"GET / HTTP/1.1\r\n" * 10), 6.0)          # текст — низкая

    def test_classify_header(self):
        self.assertEqual(bot.classify_header(b"\x01\x00\x00\x00abcd"), "wg")   # ванильный WireGuard
        self.assertEqual(bot.classify_header(b"\x16\x03\x01\x00"), "tls")
        self.assertEqual(bot.classify_header(b"\xc3\xff\xff"), "quic")
        self.assertEqual(bot.classify_header(b"\x17\x9a\x2b\x4c"), "other")     # обфусцированный
        self.assertEqual(bot.classify_header(b""), "other")


class ObfsTest(unittest.TestCase):
    def test_gen_headers_distinct(self):
        for _ in range(50):
            h = bot.gen_headers()
            vals = [int(h[k]) for k in ("H1", "H2", "H3", "H4")]
            self.assertEqual(len(set(vals)), 4)          # все различны
            self.assertTrue(all(v >= 5 for v in vals))   # не 1..4 (типы WireGuard)

    def test_set_conf_param_only_target_line(self):
        conf = ("[Interface]\nPrivateKey = X\nH1 = 1\nH2 = 2\n\n"
                "[Peer]\nPublicKey = Y\nAllowedIPs = 0.0.0.0/0\n")
        out = bot._set_conf_param(conf, "H1", "123456")
        self.assertIn("H1 = 123456", out)
        self.assertIn("H2 = 2", out)                     # соседний не тронут
        self.assertIn("PublicKey = Y", out)              # [Peer] не тронут
        self.assertIn("AllowedIPs = 0.0.0.0/0", out)


class ClientFilterTest(unittest.TestCase):
    def _c(self, name="Мама", ip="10.8.1.2", hs=0, pub="P"):
        return {"name": name, "ip": ip, "hs": hs, "pub": pub}

    def test_query_name_and_ip(self):
        c = self._c("Мама iPhone", "10.8.1.7")
        self.assertTrue(bot.client_matches(c, "мама", "all", 0, "2999-01-01"))   # регистр не важен
        self.assertTrue(bot.client_matches(c, "1.7", "all", 0, "2999-01-01"))    # по IP
        self.assertFalse(bot.client_matches(c, "папа", "all", 0, "2999-01-01"))

    def test_mode_online(self):
        import time as _t
        now = _t.time()
        self.assertTrue(bot.client_matches(self._c(hs=now), "", "online", now, "2999-01-01"))
        self.assertFalse(bot.client_matches(self._c(hs=0), "", "online", now, "2999-01-01"))

    def test_mode_all_passes(self):
        self.assertTrue(bot.client_matches(self._c(), "", "all", 0, "2999-01-01"))


class CidrValidationTest(unittest.TestCase):
    def test_valid(self):
        for v in ("203.0.113.7", "203.0.113.0/24", "10.0.0.0/8", "1.1.1.1/32"):
            self.assertTrue(bot.valid_cidr(v), v)

    def test_invalid(self):
        for v in ("", "не ip", "203.0.113", "256.0.0.1", "10.0.0.0/33", "a.b.c.d", "1.2.3.4/"):
            self.assertFalse(bot.valid_cidr(v), v)


class BlockDetectTest(unittest.TestCase):
    def test_block_suspected_true(self):
        # сервер в сети, пик активных был >=3, сейчас 0, прошло >3 мин после перезапуска
        self.assertTrue(bot.block_suspected(0, 5, True, 600))

    def test_not_when_clients_active(self):
        self.assertFalse(bot.block_suspected(2, 5, True, 600))

    def test_not_when_low_peak(self):
        self.assertFalse(bot.block_suspected(0, 2, True, 600))

    def test_not_when_egress_down(self):
        self.assertFalse(bot.block_suspected(0, 5, False, 600))   # это проблема сервера, не блокировка

    def test_not_right_after_restart(self):
        self.assertFalse(bot.block_suspected(0, 5, True, 60))


class ClientConfTest(unittest.TestCase):
    def test_build_client_conf(self):
        iface = bot.block_items(bot.split_blocks(SERVER_CONF)[0])
        orig = bot.server_ip
        bot.server_ip = lambda: "203.0.113.5"
        try:
            text = bot.build_client_conf("PRIV", "10.8.1.7", iface, "SPUB", "PSK")
        finally:
            bot.server_ip = orig
        self.assertIn("Address = 10.8.1.7/32", text)
        self.assertIn("Endpoint = 203.0.113.5:51820", text)
        self.assertIn("Jc = 4", text)
        self.assertIn("H4 = 4444", text)
        for server_only in ("ListenPort", "PostUp", "c2VydmVy"):
            self.assertNotIn(server_only, text)

    def test_conf_filename(self):
        self.assertEqual(bot.conf_filename("Мама iPhone", "10.8.1.2"), "awg-mamaiPhone.conf")
        self.assertEqual(bot.conf_filename("!!!", "10.8.1.42"), "awg-42.conf")
        name = bot.conf_filename("Очень длинное имя клиента", "10.8.1.2")
        self.assertLessEqual(len(name) - len(".conf"), 15)   # имя туннеля WireGuard — до 15 символов


class ConnectivityTest(unittest.TestCase):
    """IPv6 заворачивается в туннель только при route_ipv6; иначе — только IPv4 (фикс Gemini/Google)."""

    def tearDown(self):
        bot.CFG.pop("route_ipv6", None)

    def test_allowed_ips_default_ipv4_only(self):
        bot.CFG.pop("route_ipv6", None)
        self.assertEqual(bot.client_allowed_ips(), "0.0.0.0/0")

    def test_allowed_ips_with_ipv6(self):
        bot.CFG["route_ipv6"] = True
        self.assertEqual(bot.client_allowed_ips(), "0.0.0.0/0, ::/0")

    def test_build_conf_no_ipv6_blackhole_by_default(self):
        bot.CFG.pop("route_ipv6", None)
        iface = bot.block_items(bot.split_blocks(SERVER_CONF)[0])
        orig = bot.server_ip
        bot.server_ip = lambda: "203.0.113.5"
        try:
            text = bot.build_client_conf("PRIV", "10.8.1.7", iface, "SPUB", "PSK")
        finally:
            bot.server_ip = orig
        self.assertIn("AllowedIPs = 0.0.0.0/0", text)
        self.assertNotIn("::/0", text)


class ReissueIpv6Test(FakeAwg):
    def setUp(self):
        super().setUp()
        self._sent = []
        self.patch("send", lambda *a, **k: self._sent.append(a))
        self.patch("send_client_conf", lambda *a, **k: None)

    def tearDown(self):
        bot.CFG.pop("route_ipv6", None)
        super().tearDown()

    def test_reissue_switches_off_ipv6(self):
        bot.CFG["route_ipv6"] = True
        c = bot.create_client("Тест")
        self.assertIn("::/0", c["conf"])
        bot.CFG["route_ipv6"] = False
        reissued, unowned, appmade = bot.reissue_allowed_ips()
        with open(bot.conf_path(c["pub"]), encoding="utf-8") as f:
            text = f.read()
        self.assertIn("AllowedIPs = 0.0.0.0/0", text)
        self.assertNotIn("::/0", text)
        self.assertIn("Тест", unowned)   # у свежего клиента нет кабинета (owner)


class MtuTest(unittest.TestCase):
    def tearDown(self):
        bot.CFG.pop("client_mtu", None)

    def test_client_mtu_default_and_override(self):
        bot.CFG.pop("client_mtu", None)
        self.assertEqual(bot.client_mtu(), bot.CLIENT_MTU)
        bot.CFG["client_mtu"] = "1320"
        self.assertEqual(bot.client_mtu(), "1320")

    def test_recommend_mtu_overhead(self):
        orig = bot.measure_path_mtu
        bot.measure_path_mtu = lambda t: {"1.1.1.1": 1500, "8.8.8.8": 1492}[t]
        try:
            path, mtu = bot.recommend_mtu()
        finally:
            bot.measure_path_mtu = orig
        self.assertEqual(path, 1492)
        self.assertEqual(mtu, 1492 - bot.WG_OVERHEAD)

    def test_recommend_mtu_clamped_low(self):
        orig = bot.measure_path_mtu
        bot.measure_path_mtu = lambda t: 1320
        try:
            _, mtu = bot.recommend_mtu()
        finally:
            bot.measure_path_mtu = orig
        self.assertEqual(mtu, bot.MTU_MIN)

    def test_measure_path_mtu_binsearch(self):
        orig = bot._ping_df
        bot._ping_df = lambda target, payload: payload <= 1400 - 28
        try:
            self.assertEqual(bot.measure_path_mtu("1.1.1.1"), 1400)
        finally:
            bot._ping_df = orig

    def test_measure_path_mtu_unreachable(self):
        orig = bot._ping_df
        bot._ping_df = lambda target, payload: False
        try:
            self.assertEqual(bot.measure_path_mtu("1.1.1.1"), 0)
        finally:
            bot._ping_df = orig


class DiagTest(unittest.TestCase):
    """Диагностика «почему не работает приложение»: разбор DNS + вердикт по RU/AdGuard."""

    @staticmethod
    def _dns_response(ips):
        import struct as _s
        qname = b"\x03www\x07example\x03com\x00"
        pkt = _s.pack(">HHHHHH", 0x1234, 0x8180, 1, len(ips), 0, 0) + qname + _s.pack(">HH", 1, 1)
        for ip in ips:
            pkt += b"\xc0\x0c" + _s.pack(">HHIH", 1, 1, 60, 4) + bytes(int(o) for o in ip.split("."))
        return pkt

    def test_dns_parse_with_compression(self):
        import socket as _sock
        pkt = self._dns_response(["93.184.216.34", "0.0.0.0"])

        class FakeSock:
            def settimeout(self, t): pass
            def sendto(self, d, addr): pass
            def recvfrom(self, n): return pkt, ("1.1.1.1", 53)
            def close(self): pass

        orig = _sock.socket
        _sock.socket = lambda *a, **k: FakeSock()
        try:
            ips = bot.dns_a("www.example.com", "1.1.1.1")
        finally:
            _sock.socket = orig
        self.assertEqual(ips, ["93.184.216.34", "0.0.0.0"])

    def _patch(self, **kw):
        self._saved = {k: getattr(bot, k) for k in kw}
        for k, v in kw.items():
            setattr(bot, k, v)

    def tearDown(self):
        for k, v in getattr(self, "_saved", {}).items():
            setattr(bot, k, v)

    def test_diagnose_ru_blocked_offers_allow(self):
        self._patch(dns_a=lambda d, s, timeout=3: ["5.3.1.1"],
                    ipset_member=lambda setname, ip: setname == "ru_v4",
                    ru_ipset_count=lambda: 1000)
        text, kb = bot.diagnose_domain("app.example.ru")
        self.assertIn("блокировки RU", text)
        flat = [b for row in kb for b in row]
        self.assertTrue(any(b["callback_data"] == "diagallow:5.3.1.1" for b in flat))

    def test_diagnose_adguard_block(self):
        self._patch(dns_a=lambda d, s, timeout=3: ["93.184.216.34"] if s == "1.1.1.1" else ["0.0.0.0"],
                    ipset_member=lambda setname, ip: False,
                    ru_ipset_count=lambda: 0)
        text, kb = bot.diagnose_domain("ads.example.com")
        self.assertIn("AdGuard блокирует", text)

    def test_diagnose_all_clear(self):
        self._patch(dns_a=lambda d, s, timeout=3: ["93.184.216.34"],
                    ipset_member=lambda setname, ip: False,
                    ru_ipset_count=lambda: 1000)
        bot.CFG.pop("route_ipv6", None)
        text, kb = bot.diagnose_domain("www.google.com")
        self.assertIn("домен доступен", text)


class LoadGraphTest(unittest.TestCase):
    def test_sparkline_empty(self):
        self.assertEqual(bot.sparkline([]), "—")

    def test_sparkline_bounds_and_len(self):
        s = bot.sparkline([0, 50, 100], 0, 100)
        self.assertEqual((s[0], s[-1]), ("▁", "█"))
        self.assertEqual(len(bot.sparkline([1, 2, 3, 4, 5])), 5)

    def test_view_load_empty_state(self):
        for d in bot._hist.values():
            d.clear()
        text, _ = bot.view_load()
        self.assertIn("собирается", text)


class IfaceTest(unittest.TestCase):
    SAMPLE = ('[{"ifname":"lo","addr_info":[{"family":"inet","local":"127.0.0.1","scope":"host"}]},'
              '{"ifname":"eth0","operstate":"UP","addr_info":['
              '{"family":"inet","local":"203.0.113.5","scope":"global"},'
              '{"family":"inet","local":"203.0.113.6","scope":"global"},'
              '{"family":"inet6","local":"2001:db8::1","scope":"global"},'
              '{"family":"inet6","local":"fe80::1","scope":"link"}]}]')

    def test_list_ifaces(self):
        orig = bot.run
        bot.run = lambda cmd, **k: (0, self.SAMPLE, "") if cmd[:2] == ["ip", "-j"] else (0, "", "")
        try:
            ifs = bot.list_ifaces()
        finally:
            bot.run = orig
        self.assertNotIn("lo", [i["name"] for i in ifs])
        eth = next(i for i in ifs if i["name"] == "eth0")
        self.assertEqual(eth["global_v4"], ["203.0.113.5", "203.0.113.6"])
        self.assertIn("2001:db8::1", eth["v6"])
        self.assertNotIn("fe80::1", eth["v6"])     # link-local исключён
        self.assertTrue(eth["up"])


class ProtoIpTest(unittest.TestCase):
    def tearDown(self):
        for k in ("awg_ip", "xray_ip"):
            bot.CFG.pop(k, None)

    def test_public_ips(self):
        orig = bot.run
        bot.run = lambda cmd, **k: (0, IfaceTest.SAMPLE, "") if cmd[:2] == ["ip", "-j"] else (0, "", "")
        try:
            self.assertEqual(bot.public_ips(), ["203.0.113.5", "203.0.113.6"])
        finally:
            bot.run = orig

    def test_endpoint_ip_override(self):
        orig = bot.server_ip
        bot.server_ip = lambda: "1.1.1.1"
        try:
            self.assertEqual(bot.awg_endpoint_ip(), "1.1.1.1")     # авто
            bot.CFG["awg_ip"] = "203.0.113.6"
            self.assertEqual(bot.awg_endpoint_ip(), "203.0.113.6")
            bot.CFG["xray_ip"] = "203.0.113.7"
            self.assertEqual(bot.xray_ip(), "203.0.113.7")
        finally:
            bot.server_ip = orig

    def test_set_endpoint_ip(self):
        text = "[Peer]\nEndpoint = 203.0.113.5:51820\nPersistentKeepalive = 25\n"
        out = bot._set_endpoint_ip(text, "203.0.113.6")
        self.assertIn("Endpoint = 203.0.113.6:51820", out)
        self.assertNotIn("203.0.113.5", out)


class MultiServerTest(unittest.TestCase):
    def tearDown(self):
        bot.CFG.pop("servers", None)

    def test_parse_ssh_line(self):
        self.assertEqual(bot.parse_ssh_line("root@1.2.3.4 pass Berlin"),
                         ("root", "1.2.3.4", 22, "pass", "Berlin"))
        self.assertEqual(bot.parse_ssh_line("user@host:2222 secret"),
                         ("user", "host", 2222, "secret", ""))
        self.assertIsNone(bot.parse_ssh_line("badinput"))
        self.assertIsNone(bot.parse_ssh_line("noatsign pass"))

    def test_ssh_argv(self):
        argv = bot.ssh_argv({"host": "1.2.3.4", "user": "root", "port": 2222})
        self.assertIn("root@1.2.3.4", argv)
        self.assertIn("2222", argv)
        self.assertIn("BatchMode=yes", argv)

    def test_registry(self):
        bot.servers().append({"id": "s1", "name": "N", "host": "h", "port": 22, "user": "root"})
        self.assertIsNotNone(bot.server_by_id("s1"))
        self.assertIsNone(bot.server_by_id("nope"))

    def test_server_probe_mocked(self):
        orig = bot.ssh_run
        bot.ssh_run = lambda srv, cmd, timeout=30: (0, "amnezia-awg2\nadguardhome\n---\nLinux 6.1\n", "")
        try:
            ok, info = bot.server_probe({"host": "h", "user": "root", "port": 22})
        finally:
            bot.ssh_run = orig
        self.assertTrue(ok)
        self.assertIn("найден", info)


class XrayAccountTest(unittest.TestCase):
    def setUp(self):
        bot.CFG.setdefault("clients", {})["PX"] = {"xray_uuid": "u"}

    def tearDown(self):
        bot.CFG.get("clients", {}).pop("PX", None)

    def test_delta_active_and_reset(self):
        traffic = {}
        m = bot.cur_month()
        active, _ = bot.account_xray(traffic, m, {"PX": {"up": 100, "down": 200}})
        self.assertEqual(active, set())                 # первая фиксация — только база
        self.assertEqual((traffic["PX"]["rx"], traffic["PX"]["tx"]), (0, 0))
        active, _ = bot.account_xray(traffic, m, {"PX": {"up": 150, "down": 500}})
        self.assertIn("PX", active)
        self.assertEqual((traffic["PX"]["rx"], traffic["PX"]["tx"]), (50, 300))
        bot.account_xray(traffic, m, {"PX": {"up": 10, "down": 20}})   # сброс счётчика XRay
        self.assertEqual((traffic["PX"]["rx"], traffic["PX"]["tx"]), (60, 320))


class RollbackTest(unittest.TestCase):
    def tearDown(self):
        bot.CFG.pop("rollback_to", None)

    def test_rollback_target(self):
        bot.CFG.pop("rollback_to", None)
        self.assertEqual(bot.rollback_target(), bot.ROLLBACK_DEFAULT)
        bot.CFG["rollback_to"] = "v1.3.1"
        self.assertEqual(bot.rollback_target(), "1.3.1")   # 'v' срезается


class OnboardingTest(unittest.TestCase):
    def test_links_official(self):
        t = bot.onboarding_text()
        self.assertIn("amnezia.org/downloads", t)
        self.assertIn("github.com/amnezia-vpn/amnezia-client/releases", t)

    def test_howto_back_target(self):
        self.assertEqual(bot.view_howto(True)[1][0][0]["callback_data"], "my")
        self.assertEqual(bot.view_howto(False)[1][0][0]["callback_data"], "menu")


class RemindersTest(unittest.TestCase):
    def setUp(self):
        self._sent = []
        self._send = bot.send
        bot.send = lambda chat, text, kb=None: self._sent.append((chat, text))
        bot.CFG.setdefault("clients", {})["PUBX"] = {"owner": 555}

    def tearDown(self):
        bot.send = self._send
        bot.CFG.get("clients", {}).pop("PUBX", None)

    def test_days_until(self):
        self.assertEqual(bot.days_until("2026-01-10", "2026-01-07"), 3)
        self.assertEqual(bot.days_until("2026-01-07", "2026-01-07"), 0)
        self.assertEqual(bot.days_until("2026-01-05", "2026-01-07"), -2)

    def test_expiry_reminder_dedup_then_one_day(self):
        bot.CFG["clients"]["PUBX"]["expires"] = "2026-01-10"
        bot.send_user_reminders("PUBX", bot.cdata("PUBX"), 0, "2026-01-07")
        bot.send_user_reminders("PUBX", bot.cdata("PUBX"), 0, "2026-01-07")   # повтор не шлём
        self.assertEqual(len(self._sent), 1)
        self.assertIn("через 3 дня", self._sent[0][1])
        bot.send_user_reminders("PUBX", bot.cdata("PUBX"), 0, "2026-01-09")   # за день
        self.assertEqual(len(self._sent), 2)
        self.assertIn("завтра", self._sent[1][1])

    def test_traffic_reminder_dedup(self):
        bot.CFG["clients"]["PUBX"]["limit_gb"] = 10
        used = int(9.5 * bot.GB)
        bot.send_user_reminders("PUBX", bot.cdata("PUBX"), used, "2026-01-15")
        bot.send_user_reminders("PUBX", bot.cdata("PUBX"), used, "2026-01-15")
        self.assertEqual(len(self._sent), 1)
        self.assertIn("лимита", self._sent[0][1])

    def test_no_owner_no_reminder(self):
        bot.CFG["clients"]["PUBX"].pop("owner", None)
        bot.CFG["clients"]["PUBX"]["expires"] = "2026-01-10"
        bot.send_user_reminders("PUBX", bot.cdata("PUBX"), 0, "2026-01-07")
        self.assertEqual(self._sent, [])


class ShareDetectorTest(unittest.TestCase):
    """Пороги из эксперимента в README: 1 устройство — 0 смен / 3 рукопожатия; 2 устройства — от 4 / 10."""

    def test_single_device(self):
        self.assertFalse(bot.share_suspected(1, 0, 3))
        self.assertFalse(bot.share_suspected(2, 1, 3))    # одна смена сети (Wi-Fi -> LTE)

    def test_two_devices(self):
        self.assertTrue(bot.share_suspected(2, 4, 10))
        self.assertTrue(bot.share_suspected(3, 38, 14))

    def test_many_changes_without_handshakes(self):
        self.assertTrue(bot.share_suspected(2, 10, 0))
        self.assertFalse(bot.share_suspected(2, 9, 0))

    def test_one_endpoint_never(self):
        self.assertFalse(bot.share_suspected(1, 50, 50))


class SplitFileTest(unittest.TestCase):
    def test_ru_list_and_local_nets(self):
        tmp = tempfile.mkdtemp()
        orig = bot.RU_CACHE
        bot.RU_CACHE = os.path.join(tmp, "ru_v4.txt")
        try:
            with open(bot.RU_CACHE, "w") as f:
                f.write("5.3.0.0/16\n5.3.1.0/24\n95.24.0.0/14\n")
            data, n = bot.split_file()
        finally:
            bot.RU_CACHE = orig
            shutil.rmtree(tmp)
        nets = [ipaddress.ip_network(x["hostname"]) for x in json.loads(data)]
        self.assertEqual(n, len(nets))

        def covered(ip):
            return any(ipaddress.ip_address(ip) in net for net in nets)

        self.assertTrue(covered("5.3.1.1"))
        self.assertTrue(covered("10.1.2.3"))
        self.assertTrue(covered("172.29.173.1"))
        self.assertFalse(covered("172.29.172.253"), "AdGuard должен оставаться в VPN")
        self.assertFalse(covered("8.8.8.8"))

    def test_empty_list_raises(self):
        orig = bot.RU_CACHE
        bot.RU_CACHE = "/nonexistent/ru.txt"
        try:
            with self.assertRaises(RuntimeError):
                bot.split_file()
        finally:
            bot.RU_CACHE = orig


class KitOptionsTest(FakeAwg):
    def test_set_kit_option(self):
        with open(bot.KIT_OPTIONS, "w") as f:
            f.write("# comment\nKIT_VERSION=1.1\nRU_BLOCK=1\nRU_DNS=1\n")
        bot.set_kit_option("RU_BLOCK", 0)
        bot.set_kit_option("NEW", 1)
        with open(bot.KIT_OPTIONS) as f:
            self.assertEqual(f.read(), "# comment\nKIT_VERSION=1.1\nRU_BLOCK=0\nRU_DNS=1\nNEW=1\n")

    def test_missing_options_file_is_ignored(self):
        bot.set_kit_option("RU_BLOCK", 0)
        self.assertFalse(os.path.exists(bot.KIT_OPTIONS))


CLIENT_CONF = """[Interface]
PrivateKey = cPRIVKEY
Address = 10.8.1.2/32
DNS = 1.1.1.1, 1.0.0.1
MTU = 1376
Jc = 6
Jmin = 10
Jmax = 50
S1 = 12
S2 = 12
S3 = 12
S4 = 12
H1 = 1
H2 = 2
H3 = 3
H4 = 4
HeaderProtectionKey = xEX1Pjj+SNmQxXO3kr1YPsyCbPkvwYn7Xg/x4JrJ0Zw=
RekeyAfterTime = 100-120
RandomTrailers = on
DisableCookies = on

[Peer]
PublicKey = sPUBKEY
PresharedKey = PSKKEY
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 203.0.113.5:51820
PersistentKeepalive = 25
"""


class VpnUriTest(unittest.TestCase):
    def test_roundtrip_and_server_name(self):
        uri = bot.build_vpn_uri(CLIENT_CONF, "Мой сервер")
        self.assertTrue(uri.startswith("vpn://"))
        o = bot.decode_vpn_uri(uri)
        self.assertEqual(o["description"], "Мой сервер")        # имя, видимое пользователю
        self.assertEqual(o["defaultContainer"], "amnezia-awg")
        self.assertEqual(o["hostName"], "203.0.113.5")
        awg = o["containers"][0]["awg"]
        self.assertEqual(o["containers"][0]["container"], "amnezia-awg")
        self.assertEqual(awg["transport_proto"], "udp")
        self.assertEqual(awg["port"], "51820")
        self.assertEqual(o["format_version"], 1)
        last = json.loads(awg["last_config"])
        self.assertEqual(last["client_ip"], "10.8.1.2/32")
        self.assertEqual(last["client_priv_key"], "cPRIVKEY")
        self.assertEqual(last["server_pub_key"], "sPUBKEY")
        self.assertEqual(last["psk_key"], "PSKKEY")
        self.assertEqual(last["port"], 51820)
        self.assertEqual(last["H1"], "1")
        self.assertEqual(last["allowed_ips"], ["0.0.0.0/0", "::/0"])
        self.assertIn("[Interface]", last["config"])
        # все параметры AmneziaWG 2.0 из [Interface] должны быть отдельными полями
        for k, v in (("S3", "12"), ("S4", "12"), ("HeaderProtectionKey", "xEX1Pjj+SNmQxXO3kr1YPsyCbPkvwYn7Xg/x4JrJ0Zw="),
                     ("RekeyAfterTime", "100-120"), ("RandomTrailers", "on"), ("DisableCookies", "on")):
            self.assertEqual(last[k], v)
        # базовые WG-ключи не дублируются отдельными полями
        for k in ("PrivateKey", "Address", "DNS", "MTU"):
            self.assertNotIn(k, last)

    def test_length_prefix(self):
        import struct as _s, base64 as _b, zlib as _z
        uri = bot.build_vpn_uri(CLIENT_CONF, "x")
        raw = uri[6:] + "=" * (-len(uri[6:]) % 4)
        blob = _b.urlsafe_b64decode(raw)
        self.assertEqual(_s.unpack(">I", blob[:4])[0], len(_z.decompress(blob[4:])))

    def test_srv_name_default(self):
        bot.CFG.pop("server_name", None)
        self.assertEqual(bot.srv_name(), "AmneziaWG")
        bot.CFG["server_name"] = "   "
        self.assertEqual(bot.srv_name(), "AmneziaWG")
        bot.CFG["server_name"] = "Berlin-1"
        self.assertEqual(bot.srv_name(), "Berlin-1")
        bot.CFG.pop("server_name", None)


class FormatTest(unittest.TestCase):
    def test_hb(self):
        self.assertEqual(bot.hb(0), "0 Б")
        self.assertEqual(bot.hb(1536), "1.5 КБ")
        self.assertEqual(bot.hb(3 * 1024 ** 3), "3.0 ГБ")

    def test_dur(self):
        self.assertEqual(bot.dur(59), "0 мин")
        self.assertEqual(bot.dur(3 * 3600 + 120), "3 ч 2 мин")
        self.assertEqual(bot.dur(2 * 86400 + 5 * 3600), "2 д 5 ч")


if __name__ == "__main__":
    unittest.main()
