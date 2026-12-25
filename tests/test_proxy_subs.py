from contextlib import redirect_stderr, redirect_stdout
import io
import json
import urllib.parse
import os
from pathlib import Path
import re
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import claude_open
import proxy
import proxy_sandbox
import codex_harness
import harness_launch
import open_flow
import restart_job

# proxy.run переносит выключатели защиты в закрытый файл рядом с config: настоящие настройки тесты не трогают
_CONFIG_DIR = tempfile.TemporaryDirectory()
_CONFIG = patch.object(proxy.mnrhlib, "CONFIG", os.path.join(_CONFIG_DIR.name, "config"))


def setUpModule():
    _CONFIG.start()


def tearDownModule():
    _CONFIG.stop()
    _CONFIG_DIR.cleanup()



class Folder(unittest.TestCase):
    """Настройка proxy во временной папке: основная подписка и subs.json."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        tmp = self.tmp.name
        self.patch = patch.multiple(proxy, CONF_DIR=tmp, CONFIG=f"{tmp}/config.yaml",
                                    SUB_URL=f"{tmp}/subscription.url", SUB_FILE=f"{tmp}/subscription.txt",
                                    STATE=f"{tmp}/state", LOCK=f"{tmp}/lock", HOLDERS=f"{tmp}/state/holders", LAST=f"{tmp}/state/last",
                                    ROUTES=f"{tmp}/state/routes.json",
                                    EXIT=f"{tmp}/state/exit.json", PAGE=f"{tmp}/state/exit.html",
                                    STRICT_CHECK=f"{tmp}/state/strict-check.json", PIDFILE=f"{tmp}/state/mihomo.pid",
                                    WATCH_PID=f"{tmp}/state/watch.pid", WATCH_LOG=f"{tmp}/state/watch.log")
        self.patch.start()
        self.listen = patch.object(proxy, "listening", return_value=False)
        self.listen.start()

    def tearDown(self):
        self.listen.stop()
        self.patch.stop()
        self.tmp.cleanup()

    def main(self, country="", only=""):
        proxy.write_config("https://main.example.test/sub", 17890, country, only)

    def extra(self, name, port, country="", only=""):
        data = proxy.read_subs()
        data[name] = {"port": port, "country": country, "only": only}
        proxy.save_subs(proxy.place_main_port(data))
        proxy.rerender()

    def config(self):
        return Path(proxy.CONFIG).read_text()


class Config(Folder):
    def test_emoji_filter_stays_readable_for_yaml(self):
        """\\ud83c\\uddf0 из json.dumps YAML не понимает, и mihomo с таким конфигом не поднимается."""
        self.main("KZ", "🇰🇿")
        self.assertIn('filter: "🇰🇿"', self.config())
        self.assertNotIn("\\ud83", self.config())
        self.assertEqual(proxy.set_line("a: 1\nb: 2\n", "a", 'a: "/Users/иван\\u0438"'), 'a: "/Users/иван\\u0438"\nb: 2\n')

    def test_one_subscription_keeps_the_old_config(self):
        self.main("KZ", "KZ")
        text = self.config()
        self.assertIn("use: [vps]", text)
        self.assertNotIn("in-main", text)
        self.assertIn("proxy: PROBE", text)
        self.assertFalse(os.path.exists(proxy.subs_meta()))
        self.assertEqual(proxy.main_only(), "KZ")
        self.assertEqual(proxy.all_ports(), {None: 17890})

    def test_extra_subscription_gets_a_group_and_a_port(self):
        self.main()
        self.extra("home", 17895, "SE", "^se")
        text = self.config()
        self.assertIn("use: [vps, home]", text)
        self.assertIn("path: ./subs/home.txt\n    filter: \"^se\"", text)
        self.assertIn("    - MATCH,GATE-home\n", text)
        self.assertIn("    - MATCH,GATE-main\n", text)
        ports = proxy.all_ports()
        self.assertEqual(ports[None], 17890)
        self.assertEqual(ports["home"], 17895)
        self.assertNotIn(ports[proxy.MAIN], (17890, 17895))

    def test_cascade_keeps_the_country_of_the_main_subscription(self):
        self.main("KZ")
        self.extra("kz2", 17895, "KZ")
        self.extra("se", 17896, "SE")
        self.extra("any", 17897)
        self.assertIn("use: [vps, kz2]\n", self.config())
        self.assertEqual(proxy.cascade_subs(), ["main", "kz2"])
        self.assertEqual(proxy.sub_providers(None), ["vps", "kz2"])
        self.assertEqual(proxy.sub_providers("se"), ["se"])
        self.assertIn("    - MATCH,GATE-se\n", self.config())

    def test_resolve_sub(self):
        self.main()
        # -x main запоминается и без дополнительных: порт у нее пока общий с каскадом
        self.assertEqual(proxy.resolve_sub("main"), "main")
        self.assertEqual(proxy.sub_port("main"), 17890)
        self.assertEqual(proxy.sub_group("main"), "VPS")
        self.assertEqual(proxy.exit_file("main"), proxy.EXIT)
        self.extra("home", 17895)
        self.assertIsNone(proxy.resolve_sub(None))
        self.assertEqual(proxy.resolve_sub("main"), "main")
        self.assertEqual(proxy.resolve_sub("home"), "home")
        with self.assertRaises(proxy.ProxyError):
            proxy.resolve_sub("work")

    def test_setup_keeps_extra_subscriptions(self):
        self.main()
        self.extra("home", 17895)
        self.main("KZ")
        self.assertIn("home", proxy.extra_subs())
        self.assertIn("    - MATCH,GATE-home\n", self.config())

    def test_bad_names_in_subs_json_are_ignored(self):
        self.main()
        proxy.write_private(proxy.subs_meta(), json.dumps(
            {"../x": {"port": 1}, "vps": {"port": 2}, "ok": {"port": 17895}, "bad": {"port": "1"}}).encode())
        self.assertEqual(list(proxy.extra_subs()), ["ok"])

    def test_private_networks_go_direct_without_dns_and_loopback_stays_on_the_proxy(self):
        text = proxy.render_config(17890, "", "", {"main": {"port": 17892}, "home": {"port": 17893}})
        rules = text.split("\nrules:\n", 1)[1]
        self.assertEqual(rules.splitlines()[-1], "  - MATCH,GATE")
        for net in proxy.LAN_NETS:
            self.assertIn(f"  - IP-CIDR,{net},DIRECT,no-resolve", rules)
            self.assertEqual(text.count(f"IP-CIDR,{net},DIRECT,no-resolve"), 3)  # rules, sub-main, sub-home
        self.assertNotIn("127.", text.split("listeners:", 1)[1].replace("listen: 127.0.0.1", ""))
        self.assertIn("    rule: sub-home\n", text)
        self.assertIn("    - MATCH,GATE-home\n", text)
        self.assertIn("    proxy: PROBE\n", text)  # проверка сторожа идет только через сервер
        self.assertNotIn("proxy: GATE-", text)
        single = proxy.render_config(17890, "", "", {})
        self.assertNotIn("sub-rules", single)
        self.assertIn(proxy.LAN_MARK, single)

    def test_every_session_port_has_a_dns_tunnel_through_its_own_subscription(self):
        text = proxy.render_config(17890, "", "", {"main": {"port": 17892}, "home": {"port": 17893}})
        listeners = text.split("listeners:\n", 1)[1].split("sub-rules:", 1)[0]
        for name, port, rule in (("cascade", 17940, None), ("main", 17942, "sub-main"), ("home", 17943, "sub-home")):
            block = listeners.split(f"  - name: dns-{name}\n", 1)[1].split("  - name:", 1)[0]
            self.assertIn(f"    port: {port}\n", block)
            self.assertIn("    type: tunnel\n", block)
            self.assertIn(f"    target: {proxy.DNS_TARGET}\n", block)
            if rule:
                self.assertIn(f"    rule: {rule}\n", block)
            else:
                self.assertNotIn("rule:", block)  # каскад идет по общим правилам
        single = proxy.render_config(17890, "", "", {})
        self.assertIn("  - name: dns-cascade\n", single)
        self.assertNotIn("dns-main", single)
        self.assertIn(proxy.DNS_MARK, single)

    def test_foreign_dns_ports_are_guarded_like_foreign_proxy_ports(self):
        with patch.object(proxy, "all_ports", return_value={None: 17890, "main": 17892, "home": 17893}):
            guarded = proxy.guarded_ports(17893)
            self.assertNotIn(17893, guarded)
            self.assertNotIn(proxy.dns_port(17893), guarded)
            for q in (17890, 17892):
                self.assertIn(q, guarded)
                self.assertIn(proxy.dns_port(q), guarded)
            self.assertIn(proxy.dns_port(17893), proxy.guarded_ports(None))

    @unittest.skipUnless(shutil.which("mihomo"), "requires mihomo")
    def test_mihomo_accepts_the_config(self):
        self.main("KZ", "KZ")
        self.extra("home", 17895, "KZ")
        self.extra("se", 17896, "SE")
        line = "vless://11111111-1111-1111-1111-111111111111@a.example.com:443?security=tls&type=tcp#a\n"
        Path(proxy.SUB_FILE).write_text(line)
        os.makedirs(f"{self.tmp.name}/subs", exist_ok=True)
        for name in ("home", "se"):
            Path(proxy.sub_files(name)[1]).write_text(line)
        r = subprocess.run(["mihomo", "-t", "-d", self.tmp.name, "-f", proxy.CONFIG],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class Country(Folder):
    def exits(self, **locs):
        os.makedirs(proxy.STATE, exist_ok=True)
        for name, info in locs.items():
            key = None if name == "cascade" else name
            Path(proxy.exit_file(key)).write_text(json.dumps(info))

    def test_strict_subscription_with_another_exit_is_refused(self):
        self.main("KZ")
        self.extra("se", 17896, "SE")
        self.exits(se={"ip": "1.2.3.4", "loc": "US"}, cascade={"ip": "5.6.7.8", "loc": "KZ", "sub": "main"})
        self.assertIn("SE", proxy.country_problem("se"))
        self.assertIsNone(proxy.country_problem(None))

    def test_cascade_member_with_another_exit_is_refused(self):
        self.main("KZ")
        self.extra("kz2", 17895, "KZ")
        self.exits(cascade={"ip": "5.6.7.8", "loc": "KZ", "sub": "main"}, kz2={"ip": "1.2.3.4", "loc": "RU"})
        self.assertIn("kz2", proxy.country_problem(None))

    def test_dead_cascade_member_is_not_a_problem(self):
        self.main("KZ")
        self.extra("kz2", 17895, "KZ")
        self.exits(cascade={"ip": "5.6.7.8", "loc": "KZ", "sub": "main"}, kz2={"sub": "kz2"})
        self.assertIsNone(proxy.country_problem(None))

    def test_running_mihomo_still_checks_the_country(self):
        self.main("KZ")
        self.extra("se", 17896, "SE")
        self.exits(se={"ip": "1.2.3.4", "loc": "US"})
        with patch.object(proxy, "read_pid", return_value=1), patch.object(proxy, "listening", return_value=True), \
                patch.object(proxy, "check_owner"), patch.object(proxy, "in_session", return_value=False):
            with self.assertRaises(proxy.ProxyError):
                proxy.start(sub="se")
            self.assertIn("SE", proxy.start(strict=False, sub="se"))


class MainCountry(Folder):
    """proxy country: страна основной без новой ссылки меняет очередь, а не подтвердившийся выход откатывается."""

    def country(self, *args, running=False, exit=None):
        with patch.object(proxy, "in_session", return_value=False), \
                patch.object(proxy, "read_pid", return_value=1 if running else None), \
                patch.object(proxy, "listening", return_value=running), \
                patch.object(proxy, "restart_mihomo") as restart, patch.object(proxy, "ensure_watch"), \
                patch.object(proxy, "check_exit", return_value=(None, exit)), \
                patch("sys.stdout", new_callable=lambda: __import__("io").StringIO()):
            return proxy.country_cmd(list(args)), restart

    def test_setting_the_country_takes_other_countries_out_of_the_order(self):
        self.main()
        self.extra("kz", 17891, "KZ")
        self.assertEqual(proxy.cascade_subs(), ["main", "kz"])
        code, restart = self.country("ge")
        self.assertEqual(code, 0)
        restart.assert_not_called()
        self.assertEqual(proxy.setting("country"), "GE")
        self.assertEqual(proxy.cascade_subs(), ["main"])
        self.assertIn("https://main.example.test/sub", Path(proxy.SUB_URL).read_text())
        code, _ = self.country("-")
        self.assertEqual((code, proxy.setting("country")), (0, ""))
        self.assertEqual(proxy.cascade_subs(), ["main", "kz"])

    def test_running_mihomo_restarts_and_checks_the_exit(self):
        self.main()
        self.extra("kz", 17891, "KZ")
        code, restart = self.country("GE", running=True, exit=("1.2.3.4", "GE"))
        self.assertEqual(code, 0)
        restart.assert_called_once()

    def test_wrong_exit_rolls_back(self):
        self.main()
        self.extra("kz", 17891, "KZ")
        before = self.config()
        code, restart = self.country("GE", running=True, exit=("1.2.3.4", "KZ"))
        self.assertEqual(code, 1)
        self.assertEqual(self.config(), before)
        self.assertEqual(restart.call_count, 2)

    def test_bad_code_is_refused(self):
        self.main()
        self.assertEqual(self.country("Georgia")[0], 2)
        self.assertEqual(proxy.setting("country"), "")


class EditSub(Folder):
    """proxy edit: страна, отбор серверов и ссылка подписки без удаления."""

    def edit(self, *args, running=False, exit=("1.2.3.4", "KZ"), stdin="", held=()):
        import io
        with patch.object(proxy, "in_session", return_value=False), \
                patch.object(proxy, "read_pid", return_value=1 if running else None), \
                patch.object(proxy, "listening", return_value=running), \
                patch.object(proxy, "held_subs", return_value=set(held)), patch.object(proxy, "holders", return_value=[]), \
                patch.object(proxy, "restart_mihomo") as restart, patch.object(proxy, "stop"), \
                patch.object(proxy, "ensure_watch"), patch.object(proxy, "check_exit", return_value=(None, exit)), \
                patch("sys.stdin", io.StringIO(stdin)), patch("sys.stdout", new_callable=io.StringIO) as out:
            return proxy.edit_sub(list(args)), restart, out.getvalue()

    def setUp(self):
        super().setUp()
        self.main("GE")
        self.extra("kz", 17891, "KZ", "^kz")

    def test_country_and_servers_change_in_place(self):
        code, restart, _ = self.edit("kz", "--country", "GE", "--only", "-")
        self.assertEqual(code, 0)
        restart.assert_not_called()
        self.assertEqual(proxy.extra_subs()["kz"], {"port": 17891, "country": "GE", "only": ""})
        self.assertEqual(proxy.cascade_subs(), ["main", "kz"])
        self.assertNotIn('filter: "^kz"', self.config())

    def test_new_link_comes_from_stdin_and_is_checked(self):
        url_file, sub_file = proxy.sub_files("kz")
        os.makedirs(os.path.dirname(url_file), exist_ok=True)
        Path(url_file).write_text("https://old.example.test/kz")
        Path(sub_file).write_text("old servers")
        code, restart, _ = self.edit("kz", "--link", "-", stdin="https://new.example.test/kz\n")
        self.assertEqual(code, 0)
        restart.assert_called_once()
        self.assertEqual(Path(url_file).read_text(), "https://new.example.test/kz")
        self.assertFalse(os.path.exists(sub_file))

    def test_wrong_exit_keeps_everything(self):
        url_file, _ = proxy.sub_files("kz")
        os.makedirs(os.path.dirname(url_file), exist_ok=True)
        Path(url_file).write_text("https://old.example.test/kz")
        before = self.config()
        code, _, _ = self.edit("kz", "--link", "-", "--country", "SE", stdin="https://new.example.test/kz\n")
        self.assertEqual(code, 1)
        self.assertEqual(Path(url_file).read_text(), "https://old.example.test/kz")
        self.assertEqual(proxy.extra_subs()["kz"]["country"], "KZ")
        self.assertEqual(self.config(), before)

    def test_main_servers_filter(self):
        code, _, _ = self.edit("main", "--only", "^ge")
        self.assertEqual(code, 0)
        self.assertEqual(proxy.main_only(), "^ge")
        self.assertEqual(proxy.setting("country"), "GE")

    def test_refusals(self):
        self.assertEqual(self.edit("nope", "--country", "GE")[0], 2)
        self.assertEqual(self.edit("main", "--link", "-", stdin="https://x.test\n")[0], 2)
        self.assertEqual(self.edit("kz")[0], 2)
        self.assertEqual(self.edit("kz", "--only", "(")[0], 2)
        self.assertEqual(self.edit("kz", "--link", "-", stdin="https://x.test\n", held=("kz",))[0], 1)


class FakeMihomo:
    def __init__(self, groups, providers):
        self.groups, self.providers, self.puts = dict(groups), providers, []

    dead = ()  # серверы, у которых проверка задержки не проходит

    def __call__(self, path, method="GET", body=None, timeout=2):
        kind, _, name = path.strip("/").partition("/")
        node = re.match(r"/providers/proxies/([^/]+)/([^/]+)/healthcheck\?", path)
        if node:
            provider, server = map(urllib.parse.unquote, node.groups())
            if server not in [n["name"] for n in self.providers.get(provider, [])]:
                return {"message": "Resource not found"}
            return {"message": "timeout"} if server in self.dead else {"delay": 120}
        if path.endswith("/healthcheck"):
            self.checked = getattr(self, "checked", []) + [path.split("/")[3]]
            return {}
        if "/delay?" in path:
            # как настоящий mihomo: серверы подписок он знает только внутри провайдера
            return {"message": "Resource not found"}
        if path.startswith("/providers/proxies/"):
            return {"proxies": self.providers.get(path.rsplit("/", 1)[1], [])}
        if method == "PUT":
            self.groups[name] = body["name"]
            self.puts.append((name, body["name"]))
            return {}
        return {"now": self.groups[name]} if name in self.groups else {}


class CountryGuard(Folder):
    def guard(self, groups, servers, exits):
        os.makedirs(proxy.STATE, exist_ok=True)
        self.api = FakeMihomo(groups, {"vps": [{"name": "kz-1", "alive": True}],
                                       "home": [{"name": n, "alive": alive} for n, alive in servers]})
        self.probed = []

        def probe(node):
            self.probed.append(node)
            return exits.get(node)

        return proxy.Guard(api=self.api, probe=probe, log=lambda text: None)

    def setUp(self):
        super().setUp()
        self.main("KZ")
        self.extra("home", 17895, "SE")

    def test_new_server_in_the_right_country_opens(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True)], {"se-1": "SE"})
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "VPS-home")
        self.assertEqual(self.api.puts, [("GATE-home", "REJECT"), ("GATE-home", "VPS-home")])
        g.step("home")
        self.assertEqual(self.probed, ["se-1"])  # тот же сервер второй раз не проверяется

    def test_switch_to_a_checked_server_updates_the_exit_file(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("se-2", True)],
                       {"se-1": "SE", "se-2": "SE"})
        g.step("home")
        g.cache["se-2"] = ("SE", g.clock())
        self.api.groups["VPS-home"] = "se-2"
        g.step("home")
        self.assertEqual(proxy.read_exit("home")["node"], "se-2")
        self.assertNotIn("se-2", self.probed)

    def test_switch_drops_the_ip_of_the_old_server(self):
        """IP и протокол из файла выхода мерили через прежний сервер: после смены сервера их не показываем."""
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("se-2", True)],
                       {"se-1": "SE", "se-2": "SE"})
        with open(proxy.exit_file("home"), "w") as f:
            json.dump({"node": "se-1", "ip": "198.51.100.7", "proto": "vless", "loc": "se"}, f)
        g.step("home")
        self.assertEqual(proxy.read_exit("home")["ip"], "198.51.100.7")  # сервер тот же, IP остается
        g.cache["se-2"] = ("SE", g.clock())
        self.api.groups["VPS-home"] = "se-2"
        g.step("home")
        info = proxy.read_exit("home")
        self.assertEqual(info["node"], "se-2")
        self.assertNotIn("ip", info)
        self.assertNotIn("proto", info)

    def test_wrong_country_pins_a_good_server(self):
        g = self.guard({"VPS-home": "us-1", "GATE-home": "VPS-home"}, [("us-1", True), ("se-2", True)],
                       {"us-1": "US", "se-2": "SE"})
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "se-2")
        self.assertIsNone(proxy.country_problem("home"))

    def test_no_server_in_the_right_country_closes_the_subscription(self):
        g = self.guard({"VPS-home": "us-1", "GATE-home": "VPS-home"}, [("us-1", True), ("de-1", True)],
                       {"us-1": "US", "de-1": "DE"})
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "REJECT")
        self.assertIn("закрыл", proxy.country_problem("home"))
        # fallback вернулся на сервер нужной страны: ворота открываются
        self.api.providers["home"].append({"name": "se-1", "alive": True})
        self.api.groups["VPS-home"] = "se-1"
        g.probe_fn = lambda node: "SE"
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "VPS-home")
        self.assertIsNone(proxy.country_problem("home"))

    def test_gate_stays_closed_while_unchecked(self):
        """Пока сервер проверяется, ворота закрыты: первый PUT всегда REJECT."""
        g = self.guard({"VPS-home": "us-1", "GATE-home": "VPS-home"}, [("us-1", True)], {"us-1": "US"})
        g.step("home")
        self.assertEqual(self.api.puts[0], ("GATE-home", "REJECT"))
        self.assertNotIn(("GATE-home", "VPS-home"), self.api.puts)

    def test_unknown_country_is_checked_again_soon(self):
        """Проверка страны сорвалась на 15 секунд: подписка открывается через 30 секунд, а не через полчаса."""
        exits = {}
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True)], exits)
        now = [1000.0]
        g.clock = lambda: now[0]
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "REJECT")
        exits["se-1"] = "SE"
        now[0] += 28
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "REJECT")
        now[0] += 2
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "se-1")
        self.assertEqual(self.probed, ["se-1", "se-1"])

    def test_unknown_country_is_checked_less_and_less_often(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True)], {})
        now = [1000.0]
        g.clock = lambda: now[0]
        for _ in range(500):  # 1000 секунд шагами по две
            g.step("home")
            now[0] += 2
        # сразу, затем через 30, 60, 120, 240 и 300 секунд
        self.assertEqual(len(self.probed), 6)

    def test_known_wrong_country_keeps_the_long_pause(self):
        g = self.guard({"VPS-home": "us-1", "GATE-home": "VPS-home"}, [("us-1", True)], {"us-1": "US"})
        now = [1000.0]
        g.clock = lambda: now[0]
        for _ in range(500):
            g.step("home")
            now[0] += 2
        self.assertEqual(self.probed, ["us-1"])

    def test_cascade_uses_the_main_country(self):
        g = self.guard({"VPS": "kz-1", "GATE": "VPS"}, [], {"kz-1": "RU"})
        g.step(None)
        self.assertEqual(self.api.groups["GATE"], "REJECT")


class PinnedServer(CountryGuard):
    def pin(self, sub, node):
        proxy.write_pins(dict(proxy.read_pins(), **{sub: node}))

    def test_pinned_server_holds_the_gate_while_it_answers(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("se-2", True)],
                       {"se-1": "SE", "se-2": "SE"})
        self.pin("home", "se-2")
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "se-2")
        self.assertEqual(proxy.read_exit("home")["node"], "se-2")
        # fallback меняет сервер, а выход остается на закрепленном
        self.api.groups["VPS-home"] = "se-1"
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "se-2")

    def test_dead_pin_falls_back_and_returns_when_alive(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("se-2", True)],
                       {"se-1": "SE", "se-2": "SE"})
        self.pin("home", "se-2")
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "se-2")
        self.api.dead = ("se-2",)
        g.pin_alive.clear()
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "VPS-home")  # запасные после проверки страны
        self.api.dead = ()
        g.pin_alive.clear()
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "se-2")

    def test_pin_in_the_wrong_country_is_ignored(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("us-1", True)],
                       {"se-1": "SE", "us-1": "US"})
        self.pin("home", "us-1")
        g.step("home")
        self.assertNotIn(("GATE-home", "us-1"), self.api.puts)
        self.assertEqual(self.api.groups["GATE-home"], "VPS-home")

    def test_pin_that_moves_to_another_country_leaves_the_gate(self):
        """Закрепленный сервер держал ворота и начал выходить в другой стране: ворота уходят с него сразу."""
        exits = {"se-1": "SE", "se-2": "SE"}
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("se-2", True)], exits)
        self.pin("home", "se-2")
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "se-2")
        exits["se-2"] = "RU"
        g.cache.clear()
        g.step("home")
        self.assertNotEqual(self.api.groups["GATE-home"], "se-2")
        self.assertEqual(self.api.groups["GATE-home"], "VPS-home")  # запасной сервер в нужной стране
        # и после открепления ворота не возвращаются на него
        proxy.write_pins({})
        g.step("home")
        self.assertNotEqual(self.api.groups["GATE-home"], "se-2")

    def test_unpin_returns_the_gate_to_fallback(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("se-2", True)],
                       {"se-1": "SE", "se-2": "SE"})
        self.pin("home", "se-2")
        g.step("home")
        proxy.write_pins({})
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "VPS-home")
        self.assertFalse(os.path.exists(proxy.pins_file()))

    def test_cascade_takes_the_pin_of_the_first_subscription(self):
        g = self.guard({"VPS": "kz-1", "GATE": "VPS"}, [], {"kz-1": "KZ", "kz-2": "KZ"})
        self.api.providers["vps"].append({"name": "kz-2", "alive": True})
        self.pin("main", "kz-2")
        g.step(None)
        self.assertEqual(self.api.groups["GATE"], "kz-2")

    def test_idle_pin_says_why_once(self):
        """Закрепленный сервер с самого начала не отвечает: причина в журнале один раз и в файле для окна."""
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("se-2", True)],
                       {"se-1": "SE", "se-2": "SE"})
        lines = []
        g.log = lines.append
        self.api.dead = ("se-2",)
        self.pin("home", "se-2")
        with patch.object(proxy, "held_subs", return_value={"home"}):
            for _ in range(3):
                g.pin_alive.clear()
                g.step("home")
            self.assertEqual(len([x for x in lines if "не отвечает" in x]), 1)
            self.assertEqual(proxy.pin_problems(), {"home": "dead"})
            self.api.dead = ()
            g.pin_alive.clear()
            g.step("home")
            self.assertEqual(proxy.pin_problems(), {})

    def test_pin_problem_is_only_about_the_current_pin_and_live_sessions(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"}, [("se-1", True), ("us-1", True)],
                       {"se-1": "SE", "us-1": "US"})
        self.pin("home", "us-1")
        g.step("home")
        with patch.object(proxy, "held_subs", return_value={"home"}):
            self.assertEqual(proxy.pin_problems(), {"home": "country"})
            self.pin("home", "se-1")  # закрепили другой, сторож его еще не смотрел
            self.assertEqual(proxy.pin_problems(), {})
            self.pin("home", "us-1")
        with patch.object(proxy, "held_subs", return_value=set()):
            self.assertEqual(proxy.pin_problems(), {})

    def test_new_pin_is_checked_right_away(self):
        g = self.guard({"VPS-home": "se-1", "GATE-home": "VPS-home"},
                       [("se-1", True), ("se-2", True), ("se-3", True)], {"se-1": "SE", "se-2": "SE", "se-3": "SE"})
        self.api.dead = ("se-2",)
        self.pin("home", "se-2")
        g.step("home")
        self.pin("home", "se-3")
        g.step("home")
        self.assertEqual(self.api.groups["GATE-home"], "se-3")


class Tunnel(socketserver.StreamRequestHandler):
    """HTTP proxy для настоящего mihomo: сам отвечает 204 на любой запрос внутри CONNECT, в сеть не ходит."""

    def head(self):
        first = self.rfile.readline()
        while self.rfile.readline().strip():
            pass
        return first

    def handle(self):
        if self.head().startswith(b"CONNECT"):
            self.wfile.write(b"HTTP/1.1 200 OK\r\n\r\n")
            if self.head():
                self.wfile.write(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")


@unittest.skipUnless(shutil.which("mihomo"), "requires mihomo")
class PinnedServerInMihomo(Folder):
    """Те же ворота в настоящем mihomo: поддельный не заметил бы, что адреса запроса в нем нет."""

    def test_pin_holds_the_gate(self):
        server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Tunnel)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        socks = tempfile.TemporaryDirectory(dir="/tmp")  # путь сокета в macOS не длиннее 104 байт
        self.addCleanup(socks.cleanup)
        sock = os.path.join(socks.name, "m.sock")
        os.makedirs(f"{self.tmp.name}/subs")
        os.makedirs(proxy.STATE)
        nodes = "".join(f'  - {{name: "{n}", type: http, server: 127.0.0.1, port: {server.server_address[1]}}}\n'
                        for n in ("home 1", "home 2/b"))
        Path(proxy.CONFIG).write_text(f"""external-controller-unix: {sock}
proxy-providers:
  home:
    type: file
    path: ./subs/home.txt
    health-check: {{enable: true, url: "http://probe.test/", interval: 300}}
proxy-groups:
  - {{name: VPS-home, type: fallback, use: [home], proxies: [REJECT], url: "http://probe.test/", interval: 300}}
  - {{name: GATE-home, type: select, proxies: [VPS-home, REJECT], use: [home]}}
rules: ["MATCH,GATE-home"]
""")
        Path(self.tmp.name, "subs/home.txt").write_text("proxies:\n" + nodes)
        run = subprocess.Popen(["mihomo", "-d", self.tmp.name, "-f", proxy.CONFIG], stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL)
        self.addCleanup(run.wait)
        self.addCleanup(run.terminate)
        with patch.object(proxy, "SOCK", sock), patch.object(proxy, "probe_url", return_value="http://probe.test/"), \
                patch.object(proxy, "extra_subs", return_value={"home": {"country": "SE"}}):
            for _ in range(100):
                if proxy.mihomo_api("/proxies/GATE-home").get("now"):
                    break
                time.sleep(0.1)
            guard = proxy.Guard(probe=lambda node: "SE", log=lambda text: None)
            proxy.write_pins({"home": "home 2/b"})
            guard.step("home")
            self.assertEqual(proxy.mihomo_api("/proxies/GATE-home").get("now"), "home 2/b")


class Chain(Folder):
    def test_chained_provider_dials_through_the_relay_group(self):
        text = proxy.render_config(17890, "", "", {"main": {"port": 17892}, "res": {"port": 17893, "via": "main"},
                                                   "bad": {"port": 17894, "via": "nope"}})
        res = text.split("  res:\n", 1)[1].split("  bad:\n", 1)[0]
        self.assertIn('    override:\n      dialer-proxy: "VPS-main"\n', res)
        self.assertNotIn("dialer-proxy", text.split("  bad:\n", 1)[1].split("proxy-groups:", 1)[0])

    @unittest.skipUnless(shutil.which("mihomo"), "requires mihomo")
    def test_mihomo_accepts_a_chain(self):
        self.main()
        self.extra("res", 17895)
        data = proxy.read_subs()
        data["res"]["via"] = "main"
        proxy.save_subs(data)
        proxy.rerender()
        line = "vless://11111111-1111-1111-1111-111111111111@a.example.com:443?security=tls&type=tcp#a\n"
        Path(proxy.SUB_FILE).write_text(line)
        os.makedirs(f"{self.tmp.name}/subs", exist_ok=True)
        Path(proxy.sub_files("res")[1]).write_text(line)
        r = subprocess.run(["mihomo", "-t", "-d", self.tmp.name, "-f", proxy.CONFIG], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_bad_chains_are_refused(self):
        self.main()
        self.extra("res", 17895)
        self.extra("res2", 17896)
        data = proxy.read_subs()
        data["res2"]["via"] = "main"
        proxy.save_subs(data)
        with patch.object(proxy, "in_session", return_value=False), redirect_stderr(io.StringIO()), \
                redirect_stdout(io.StringIO()):
            self.assertEqual(proxy.chain_cmd(["main", "res"]), 2)    # основную в цепочку не ставим
            self.assertEqual(proxy.chain_cmd(["res", "res"]), 2)     # сама через себя
            self.assertEqual(proxy.chain_cmd(["res", "nope"]), 2)    # нет такой
            self.assertEqual(proxy.chain_cmd(["res", "res2"]), 2)    # res2 сама в цепочке
            self.assertEqual(proxy.chain_cmd(["res", "-"]), 0)
            self.assertEqual(proxy.remove_sub("main"), 2)
            self.assertEqual(proxy.chain_cmd([]), 0)

    def test_relay_with_chains_is_not_removed(self):
        self.main()
        self.extra("relay", 17895)
        self.extra("res", 17896)
        data = proxy.read_subs()
        data["res"]["via"] = "relay"
        proxy.save_subs(data)
        with patch.object(proxy, "in_session", return_value=False), redirect_stdout(io.StringIO()):
            self.assertEqual(proxy.remove_sub("relay"), 1)
        self.assertIn("relay", proxy.extra_subs())


class StrictTest(Folder):
    def test_refuses_inside_a_session_and_runs_the_probe_strictly(self):
        self.main()
        with patch.object(proxy, "in_session", return_value=True), redirect_stdout(io.StringIO()):
            self.assertEqual(proxy.strict_test(), 1)
        with patch.object(proxy, "in_session", return_value=False), patch.object(proxy, "run", return_value=0) as run:
            self.assertEqual(proxy.strict_test(), 0)
        cmd = run.call_args.args[0]
        self.assertEqual(Path(cmd[1]).name, "strict_probe.py")
        self.assertTrue(Path(cmd[1]).exists())
        self.assertEqual(run.call_args.kwargs, {"claude": True, "strict": True})

class OrphanMihomo(Folder):
    def runs(self, lsof, args):
        def fake(cmd, **kw):
            out = lsof if cmd[0].endswith("lsof") else args
            return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")
        return fake

    def test_our_mihomo_without_a_pid_file_is_taken_back(self):
        os.makedirs(proxy.STATE, exist_ok=True)
        mine = f"/opt/homebrew/opt/mihomo/bin/mihomo -d {proxy.CONF_DIR} -f {proxy.CONFIG}\n"
        with patch.object(proxy, "in_session", return_value=False), \
                patch.object(proxy.subprocess, "run", side_effect=self.runs("4242\n", mine)):
            self.assertTrue(proxy.adopt_orphan(17890))
        self.assertEqual(Path(proxy.PIDFILE).read_text(), "4242")

    def test_someone_else_on_the_port_is_not_taken(self):
        os.makedirs(proxy.STATE, exist_ok=True)
        for args in ("/usr/bin/python3 -m http.server 17890\n", "/opt/homebrew/bin/mihomo -d /tmp/other -f x.yaml\n"):
            with patch.object(proxy, "in_session", return_value=False), \
                    patch.object(proxy.subprocess, "run", side_effect=self.runs("4242\n", args)):
                self.assertFalse(proxy.adopt_orphan(17890))
        self.assertFalse(Path(proxy.PIDFILE).exists())

    def test_exit_that_did_not_open_reads_well(self):
        self.main("GE")
        os.makedirs(proxy.STATE, exist_ok=True)
        with patch.object(proxy, "tr", lambda ru, en: en):
            self.assertEqual(proxy.country_problem(None), "the exit didn't open, but GE is required")
        with patch.object(proxy, "tr", lambda ru, en: ru):
            self.assertEqual(proxy.country_problem(None), "выход не открылся, а нужен GE")
        Path(proxy.EXIT).write_text(json.dumps({"ip": "203.0.113.7", "loc": "KZ"}))
        with patch.object(proxy, "tr", lambda ru, en: en):
            self.assertEqual(proxy.country_problem(None), "the exit is 203.0.113.7 (KZ), but GE is required")

    def test_stop_kills_mihomo_that_ignores_sigterm(self):
        """mihomo не вышел по SIGTERM: без SIGKILL pid-файл удалился бы, а он остался сиротой на порту."""
        os.makedirs(proxy.STATE, exist_ok=True)
        Path(proxy.PIDFILE).write_text("4242")
        sent = []
        with patch.object(proxy, "read_pid", return_value=4242), \
                patch.object(proxy.os, "kill", side_effect=lambda pid, sig: sent.append(sig)), \
                patch.object(proxy, "alive", side_effect=lambda pid: proxy.signal.SIGKILL not in sent), \
                patch.object(proxy.time, "sleep"):
            proxy.stop()
        self.assertEqual(sent, [proxy.signal.SIGTERM, proxy.signal.SIGKILL])
        self.assertFalse(Path(proxy.PIDFILE).exists())

    def test_restart_setup_and_remove_see_the_orphan(self):
        with patch.object(proxy, "read_pid", return_value=None), patch.object(proxy, "listening", return_value=True), \
                patch.object(proxy, "adopt_orphan", return_value=True) as adopt:
            self.assertTrue(proxy.claim_orphan())
        adopt.assert_called_once_with(proxy.port())
        with patch.object(proxy, "read_pid", return_value=4242), patch.object(proxy, "adopt_orphan") as adopt:
            self.assertFalse(proxy.claim_orphan())
        adopt.assert_not_called()

    def test_watcher_pid_is_written_right_away(self):
        os.makedirs(proxy.STATE, exist_ok=True)
        with patch.object(proxy, "in_session", return_value=False), \
                patch.object(proxy, "watcher_alive", return_value=False), \
                patch.object(proxy.subprocess, "Popen") as popen:
            popen.return_value.pid = 777
            proxy.ensure_watch()
            self.assertEqual(Path(proxy.WATCH_PID).read_text(), "777")


class Hold(Folder):
    def test_hold_runs_cat_without_sandbox_through_the_subscription(self):
        with patch.object(proxy, "run", return_value=0) as run:
            self.assertEqual(proxy.main(["hold", "--via", "kz"]), 0)
        run.assert_called_once_with(["/bin/cat"], claude=False, sandbox=False, sub="kz", hold=True)
        with patch.object(proxy, "run", return_value=0) as run:
            proxy.main(["hold"])
        run.assert_called_once_with(["/bin/cat"], claude=False, sandbox=False, sub=None, hold=True)
        with patch.object(proxy, "run") as run, redirect_stderr(io.StringIO()):
            self.assertEqual(proxy.main(["hold", "--bogus"]), 2)
        run.assert_not_called()

    def test_browser_holders_are_not_sessions(self):
        os.makedirs(proxy.HOLDERS, exist_ok=True)
        Path(proxy.HOLDERS, str(os.getpid())).write_text("kz\n" + proxy.BROWSER_MARK)
        Path(proxy.HOLDERS, str(os.getppid())).write_text("")
        self.assertEqual(sorted(proxy.holders()), sorted([os.getpid(), os.getppid()]))
        self.assertEqual(proxy.session_holders(), [os.getppid()])
        self.assertEqual(proxy.held_subs(), {"kz", None})

    def test_session_flag_beats_the_strict_setting(self):
        for flag, setting, want in ((None, True, True), (False, True, False), (True, False, True), (None, False, False)):
            with patch.object(proxy, "strict_setting", return_value=setting):
                self.assertEqual(proxy.session_strict(True, True, flag), want, (flag, setting))
        with patch.object(proxy, "strict_setting", return_value=True):
            self.assertFalse(proxy.session_strict(False, True, None))  # Codex и proxy run
            self.assertFalse(proxy.session_strict(True, False, True))  # без песочницы

class StrictPreflight(Folder):
    def test_failed_lines_are_saved_for_the_app(self):
        os.makedirs(proxy.STATE, exist_ok=True)
        bad = subprocess.CompletedProcess([], 1, stdout="✗ прямой TCP на :443 не закрыт песочницей (код 0)\n", stderr="")
        with patch.object(proxy.subprocess, "run", return_value=bad):
            self.assertIn(":443", proxy.strict_preflight(17890, {}))
        check = proxy.read_strict_check()
        self.assertFalse(check["ok"])
        self.assertEqual(check["failed"], ["прямой TCP на :443 не закрыт песочницей (код 0)"])
        good = subprocess.CompletedProcess([], 0, stdout="", stderr="")
        with patch.object(proxy.subprocess, "run", return_value=good) as run:
            self.assertIsNone(proxy.strict_preflight(17890, {}))
        self.assertTrue(proxy.read_strict_check()["ok"])
        cmd = run.call_args.args[0]
        self.assertEqual(cmd[0], "/usr/bin/sandbox-exec")
        self.assertEqual(cmd[-2:], [proxy.STRICT_PROBE, "--quick"])
        # проверка идет в той же строгой песочнице, что и сессия
        self.assertEqual(cmd, proxy.session_command(17890, [sys.executable, proxy.STRICT_PROBE, "--quick"],
                                                    claude=True, strict=True))

    def test_strict_profile_closes_container_sockets_and_lsopen(self):
        with patch.object(proxy_sandbox, "CONTAINER_SOCKETS", ("/tmp/engine-a", "/tmp/engine-b")):
            cmd = proxy.session_command(17890, ["true"], claude=True, strict=True)
            plain = proxy.session_command(17890, ["true"], claude=True)
        profile = cmd[cmd.index("-p") + 1]
        self.assertIn("(deny lsopen)", profile)
        self.assertIn('(remote unix-socket (subpath (param "STRICT_SOCK0")))', profile)
        # запреты после разрешения localhost: в профиле побеждает последнее подходящее правило
        self.assertGreater(profile.index("(deny lsopen)"), profile.index(proxy_sandbox.STRICT_LOCALHOST))
        params = [cmd[i + 1] for i, a in enumerate(cmd[:cmd.index("-p")]) if a == "-D"]
        # и путь как есть, и после раскрытия ссылок (/tmp ведет в /private/tmp)
        self.assertEqual([p_ for p_ in params if p_.startswith("STRICT_SOCK")],
                         ["STRICT_SOCK0=/tmp/engine-a", "STRICT_SOCK1=/private/tmp/engine-a",
                          "STRICT_SOCK2=/tmp/engine-b", "STRICT_SOCK3=/private/tmp/engine-b"])
        # обычная сессия без изменений
        self.assertNotIn("lsopen", plain[plain.index("-p") + 1])
        self.assertFalse(any(a.startswith("STRICT_SOCK") for a in plain))

    def test_crash_without_output_still_counts_as_a_failure(self):
        os.makedirs(proxy.STATE, exist_ok=True)
        crash = subprocess.CompletedProcess([], 65, stdout="", stderr="sandbox-exec: sandbox_apply: Operation not permitted\n")
        with patch.object(proxy.subprocess, "run", return_value=crash):
            self.assertIn("sandbox_apply", proxy.strict_preflight(17890, {}))

    def test_strict_session_does_not_start_when_the_check_fails(self):
        self.main()
        with patch.object(proxy, "in_session", return_value=False), patch.object(proxy, "start"), \
                patch.object(proxy, "stop"), patch.object(proxy.signal, "signal"), \
                patch.object(proxy, "ensure_watch"), patch.object(proxy.host_run, "ensure"), \
                patch.object(proxy, "strict_preflight", return_value="DNS открыт") as preflight, \
                patch.object(proxy.subprocess, "Popen") as popen, redirect_stderr(io.StringIO()) as err:
            code = proxy.run(["claude"], claude=True, strict=True)
        self.assertNotEqual(code, 0)
        popen.assert_not_called()
        preflight.assert_called_once()
        self.assertIn("DNS открыт", err.getvalue())
        # без строгости проверки нет
        with patch.object(proxy, "in_session", return_value=False), patch.object(proxy, "start"), \
                patch.object(proxy, "stop"), patch.object(proxy.signal, "signal"), \
                patch.object(proxy, "ensure_watch"), patch.object(proxy.host_run, "ensure"), \
                patch.object(proxy, "strict_preflight") as preflight, \
                patch.object(proxy, "strict_setting", return_value=False), \
                patch.object(proxy.subprocess, "Popen") as popen:
            popen.return_value.wait.return_value = 0
            proxy.run(["claude"], claude=True)
        preflight.assert_not_called()

    def test_broken_check_file_is_ignored(self):
        os.makedirs(proxy.STATE, exist_ok=True)
        Path(proxy.STRICT_CHECK).write_text('{"time": "x", "ok": 1}')
        self.assertIsNone(proxy.read_strict_check())


class Sources(Folder):
    LINK = "vless://11111111-1111-1111-1111-111111111111@a.example.com:443?security=tls&type=tcp#one"

    def test_pasted_links_become_a_subscription(self):
        source, problem = proxy.resolve_source(f"{self.LINK}\n hysteria2://p@b.example.com:443#two junk")
        self.assertIsNone(problem)
        self.assertTrue(source.startswith(proxy.LINKS))
        self.main()
        Path(proxy.SUB_URL).write_text(source)
        self.assertTrue(proxy.refresh_subscription())
        text = proxy.subscription_text(Path(proxy.SUB_FILE).read_bytes())
        self.assertEqual(proxy.proxy_links(text), [self.LINK, "hysteria2://p@b.example.com:443#two"])

    def test_file_subscription_is_reread_and_kept_when_it_breaks(self):
        self.main()
        sub = Path(self.tmp.name) / "my sub.yaml"
        sub.write_text("proxies:\n  - name: a\n    type: socks5\n    server: 192.0.2.1\n    port: 1080\n")
        source, problem = proxy.resolve_source(str(sub))
        self.assertIsNone(problem)
        self.assertEqual(source, proxy.FILE + str(sub))
        Path(proxy.SUB_URL).write_text(source)
        self.assertTrue(proxy.refresh_subscription())
        sub.write_text("<html>nothing</html>")
        with redirect_stderr(io.StringIO()):
            self.assertFalse(proxy.refresh_subscription())  # прошлая копия остается
        self.assertIn("server: 192.0.2.1", Path(proxy.SUB_FILE).read_text())

    def test_bad_sources_are_refused(self):
        empty = Path(self.tmp.name) / "empty.yaml"
        empty.write_text("rules: []\n")
        for given in (str(empty), "/nonexistent/sub.yaml", "client:verge:9"):
            with patch.object(proxy, "local_profiles", return_value=[]):
                self.assertIsNotNone(proxy.resolve_source(given)[1], given)
        self.assertEqual(proxy.resolve_source("https://panel.example/sub/x"), ("https://panel.example/sub/x", None))

    def test_ask_url_reads_several_links_from_stdin(self):
        with patch("sys.stdin", io.StringIO(f"{self.LINK}\n{self.LINK.replace('#one', '#two')}\n")):
            url = proxy.ask_url("-", "usage")
        self.assertTrue(url.startswith(proxy.LINKS))
        import base64
        self.assertEqual(base64.b64decode(url[len(proxy.LINKS):]).decode().count("vless://"), 2)

    def test_client_profiles_are_found(self):
        home = Path(self.tmp.name) / "home"
        verge = home / "Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
        (verge / "profiles").mkdir(parents=True)
        (verge / "profiles.yaml").write_text(
            "current: R1\nitems:\n- uid: R1\n  type: remote\n  name: Work VPN\n  file: R1.yaml\n"
            "  url: https://panel.example/sub/abc\n  option:\n    with_proxy: false\n"
            "- uid: L2\n  type: local\n  name: Local one\n  file: L2.yaml\n- uid: m1\n  type: merge\n  file: m1.yaml\n")
        yaml = "proxies:\n  - name: a\n    type: socks5\n    server: 192.0.2.1\n    port: 1080\n"
        (verge / "profiles/R1.yaml").write_text(yaml)
        (verge / "profiles/L2.yaml").write_text(yaml)
        party = home / "Library/Application Support/mihomo-party"
        (party / "profiles").mkdir(parents=True)
        (party / "profile.yaml").write_text("items:\n  - id: p1\n    name: Party sub\n    type: remote\n"
                                            "    url: 'https://other.example/sub'\n")
        found = proxy.local_profiles(str(home))
        self.assertEqual([(p["id"], p["name"], p["source"]) for p in found],
                         [("verge:1", "Work VPN", "https://panel.example/sub/abc"),
                          ("verge:2", "Local one", proxy.FILE + str(verge / "profiles/L2.yaml")),
                          ("party:1", "Party sub", "https://other.example/sub")])
        with patch.object(proxy, "local_profiles", return_value=found):
            self.assertEqual(proxy.resolve_source("client:verge:2"), (proxy.FILE + str(verge / "profiles/L2.yaml"), None))

class ChainGuard(CountryGuard):
    def test_stuck_chain_is_rechecked(self):
        data = proxy.read_subs()
        data["home"]["via"] = "main"
        proxy.save_subs(data)
        g = self.guard({"VPS-home": "REJECT", "GATE-home": "VPS-home"}, [("se-1", False)], {})
        g.step("home")
        g.step("home")  # второй раз не раньше PIN_CHECK секунд
        self.assertEqual(self.api.checked, ["home"])

class PinCommand(Folder):
    def test_pin_and_unpin_from_the_command_line(self):
        self.main()
        Path(proxy.SUB_FILE).write_text("proxies:\n  - name: kz-1\n    type: socks5\n  - name: \"kz 2\"\n    type: socks5\n")
        with patch.object(proxy, "in_session", return_value=True), redirect_stdout(io.StringIO()):
            self.assertEqual(proxy.pin_cmd(["kz-1"]), 1)  # из песочницы сессии настройку mihomo не поменять
        with patch.object(proxy, "read_pid", return_value=None), patch.object(proxy, "in_session", return_value=False):
            self.assertEqual([n["name"] for n in proxy.server_names("main")], ["kz-1", "kz 2"])
            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(proxy.pin_cmd(["kz 2"]), 0)
                self.assertEqual(proxy.pin_cmd(["main", "nope"]), 2)
                self.assertEqual(proxy.pin_cmd(["nosub", "kz-1"]), 2)
            self.assertEqual(proxy.read_pins(), {"main": "kz 2"})
            with redirect_stdout(io.StringIO()):
                self.assertEqual(proxy.pin_cmd(["-"]), 0)
            self.assertEqual(proxy.read_pins(), {})

    def test_link_subscription_names_come_from_the_fragment(self):
        self.main()
        Path(proxy.SUB_FILE).write_text("vless://u@a.example:443?security=tls#Georgia%20one\nhysteria2://p@b.example:443#kz\n")
        with patch.object(proxy, "read_pid", return_value=None):
            self.assertEqual([n["name"] for n in proxy.server_names("main")], ["Georgia one", "kz"])

class Owner(Folder):
    def test_launch_is_refused_when_another_program_holds_the_port(self):
        self.main()
        self.extra("home", 17895)
        with patch.object(proxy, "read_pid", return_value=4242), \
                patch.object(proxy, "owned_by_mihomo", side_effect=lambda q, pid: q != 17895):
            with self.assertRaises(proxy.ProxyError):
                proxy.check_owner("home")
            proxy.check_owner(None)


class Sandbox(Folder):
    def test_claude_profile_closes_other_mihomo_ports(self):
        self.main()
        self.extra("home", 17895)
        self.extra("far", 18100)
        command = proxy.session_command(17895, ["true"], claude=True)
        profile = command[command.index("-p") + 1]
        self.assertNotIn('"localhost:17895"', profile)
        for other in (17890, proxy.sub_port("main"), 18100, 17939):
            self.assertIn(f'(deny network-outbound (remote ip "*:{other}"))', profile)

    def test_strict_profile_guards_host_run_too(self):
        self.main()
        command = proxy.session_command(17890, ["true"], claude=False)
        profile = command[command.index("-p") + 1]
        self.assertIn('(subpath (param "HOST_RUN_CONF"))', profile)
        self.assertTrue(any(a.startswith("HOST_RUN_CONF=") for a in command))

    def test_subscription_link_is_not_on_curl_argv(self):
        self.main()
        Path(proxy.SUB_URL).write_text("https://secret.example.test/sub/abc")
        got = {}

        def run(cmd, input=None, capture_output=False):
            got["cmd"], got["input"] = cmd, input
            return subprocess.CompletedProcess(cmd, 0, b"vless://u@a.example.com:443#a", b"")

        with patch.object(proxy.subprocess, "run", side_effect=run), patch.object(proxy, "physical_interface", return_value=None):
            self.assertTrue(proxy.refresh_subscription())
        self.assertFalse(any("secret" in a for a in got["cmd"]))
        self.assertIn(b"secret.example.test", got["input"])

    def test_unknown_subscription_is_refused_not_replaced_by_the_cascade(self):
        self.main()
        self.extra("home", 17895)
        with patch.object(proxy, "in_session", return_value=False), patch.object(proxy, "start") as start, \
                patch("sys.stderr"):
            self.assertEqual(proxy.run(["true"], sub="hom"), 2)
        start.assert_not_called()

    def test_host_run_open_keeps_the_session_subscription(self):
        import host_run
        with patch.dict(os.environ, {"MNRH_PROXY": "17895", "MNRH_PROXY_SUB": "home"}):
            os.environ.pop("MNRH_PROXY_STRICT", None)  # проверки могут идти и из строгой сессии
            self.assertEqual(host_run.with_session_proxy(["proj", "--", "hi"]), ["proj", "--proxy=home", "--", "hi"])
            self.assertEqual(host_run.with_session_proxy(["proj", "--proxy=se"]), ["proj", "--proxy=se"])
        with patch.dict(os.environ, {"MNRH_PROXY": "17890"}, clear=False):
            os.environ.pop("MNRH_PROXY_SUB", None)
            os.environ.pop("MNRH_PROXY_STRICT", None)
            self.assertEqual(host_run.with_session_proxy(["proj"]), ["proj"])

    def test_strict_session_opens_strict_ones(self):
        import claude_open
        import host_run
        with patch.dict(os.environ, {"MNRH_PROXY": "17895", "MNRH_PROXY_SUB": "home", "MNRH_PROXY_STRICT": "1"}):
            argv = host_run.with_session_proxy(["proj", "--", "hi"])
            self.assertEqual(argv, ["proj", "--strict", "--proxy=home", "--", "hi"])
            self.assertEqual(host_run.with_session_proxy(["proj", "--strict"]), ["proj", "--strict", "--proxy=home"])
        self.assertEqual(claude_open.host_open_command(argv)[1:],
                         ["open", "proj", "-k", "--proxy=home", "--strict", "--new", "--", "hi"])

    def test_strict_cannot_be_promised_from_a_loose_session(self):
        self.main()
        with patch.object(proxy, "in_session", return_value=True), patch.object(proxy, "start") as start, \
                patch.object(proxy.os, "execvpe") as run, patch.object(proxy, "sub_port", return_value=17890), \
                patch.dict(os.environ, {"MNRH_PROXY": "17890"}), patch("sys.stderr"):
            os.environ.pop("MNRH_PROXY_STRICT", None)
            self.assertEqual(proxy.run(["true"], strict=True), 2)
            start.assert_not_called()
            os.environ["MNRH_PROXY_STRICT"] = "1"
            proxy.run(["true"], strict=True)
            proxy.run(["true"], strict=False)  # строгость внешней сессии изнутри не снять
            self.assertEqual([c.args[2]["MNRH_PROXY_STRICT"] for c in run.call_args_list], ["1", "1"])

    def test_nested_run_cannot_pick_another_subscription(self):
        self.main()
        self.extra("home", 17895)
        with patch.dict(os.environ, {"MNRH_PROXY": "17895", "MNRH_PROXY_SUB": "home"}), \
                patch.object(proxy, "in_session", return_value=True), \
                patch("sys.stderr"):
            self.assertEqual(proxy.run(["true"], sub="main"), 2)


class Migration(Folder):
    def test_config_without_gates_is_rebuilt_and_kept_as_bak(self):
        self.main("KZ")
        old = "# mnrh-country: KZ\nmixed-port: 17890\nrules:\n  - MATCH,VPS\n  - DOMAIN,example.com,DIRECT\n"
        Path(proxy.CONFIG).write_text(old)
        with patch.object(proxy, "read_pid", return_value=None), patch.object(proxy, "in_session", return_value=False), \
                patch.object(proxy, "pin_config", side_effect=proxy.ProxyError("stop here")), patch("sys.stderr"):
            with self.assertRaises(proxy.ProxyError):
                proxy.start()
        self.assertEqual(Path(proxy.CONFIG + ".bak").read_text(), old)
        self.assertIn("MATCH,GATE", self.config())


class Sessions(Folder):
    def test_holders_remember_the_subscription(self):
        os.makedirs(proxy.HOLDERS)
        for pid, text in ((os.getpid(), "home"), (os.getppid(), "")):
            Path(proxy.HOLDERS, str(pid)).write_text(text)
        self.assertEqual(proxy.held_subs(), {"home", None})

    def test_env_names_the_subscription(self):
        self.main()
        self.extra("home", 17895)
        env = proxy.proxy_env(17895, sub="home")
        self.assertEqual(env["MNRH_PROXY"], "17895")
        self.assertEqual(env["MNRH_PROXY_SUB"], "home")
        with patch.dict(os.environ, {"MNRH_PROXY_SUB": "home"}):
            self.assertNotIn("MNRH_PROXY_SUB", proxy.proxy_env(17890))

    def test_promptsill_label_names_a_strict_subscription(self):
        self.main()
        self.extra("home", 17895)
        os.makedirs(proxy.STATE, exist_ok=True)
        info = {"ip": "1.2.3.4", "loc": "se", "proto": "vless", "sub": "home", "subs": 2}
        Path(proxy.exit_file("home")).write_text(json.dumps(info))
        Path(proxy.exit_file(None)).write_text(json.dumps(dict(info, sub="main", loc="kz")))
        env = proxy.proxy_env(17895, sub="home")
        self.assertEqual(env["PROMPTSILL_PROXY_LABEL"], "home SE")
        self.assertEqual(env["PROMPTSILL_PROXY_DETAIL"], "vless 1.2.3.4")
        self.assertEqual(proxy.proxy_env(17890)["PROMPTSILL_PROXY_LABEL"], "KZ")

    def test_promptsill_file_follows_the_cascade(self):
        self.main()
        self.extra("home", 17895)
        os.makedirs(proxy.STATE, exist_ok=True)
        info = {"ip": "1.2.3.4", "loc": "kz", "proto": "vless", "sub": "main", "subs": 2}
        Path(proxy.exit_file(None)).write_text(json.dumps(dict(info, **proxy.promptsill_view(None, info))))
        env = proxy.proxy_env(17890)
        self.assertEqual(env["PROMPTSILL_PROXY_FILE"], os.path.abspath(proxy.exit_file(None)))
        self.assertEqual(json.loads(Path(env["PROMPTSILL_PROXY_FILE"]).read_text())["label"], "main KZ")
        # сторож перевел каскад на home и закрыл его
        self.assertEqual(proxy.promptsill_view(None, dict(info, sub="home", loc="se")), {"label": "home SE", "detail": "vless 1.2.3.4", "closed": False})
        self.assertTrue(proxy.promptsill_view("home", {"blocked": True, "subs": 2})["closed"])
        self.assertEqual(proxy.promptsill_view(None, {"loc": "ge", "subs": 1, "sub": "main"})["label"], "GE")

    def test_remember_accepts_a_known_subscription(self):
        self.main()
        self.extra("home", 17895)
        self.assertEqual(proxy.remember("vps:home"), 0)
        self.assertEqual(proxy.last(), "vps:home")
        self.assertEqual(proxy.remember("vps:work"), 2)

    def test_updates_take_their_own_route(self):
        """Без своего маршрута обновление идет как сессия, с ним одинаково из любой вкладки."""
        self.main()
        self.extra("kz", 17895)
        run = [proxy.LOCAL_CLI, "proxy", "run", "--no-sandbox"]
        self.assertEqual(proxy.update_prefix(False), [])
        self.assertEqual(proxy.update_prefix(True, "kz"), run + ["--via", "kz", "--"])
        self.assertEqual(proxy.remember("ask", "updates"), 2)
        self.assertEqual(proxy.remember("vps:kz", "updates"), 0)
        self.assertEqual(proxy.target_routes(), {"updates": "vps:kz"})
        self.assertEqual(proxy.update_prefix(False), run + ["--via", "kz", "--"])
        self.assertEqual(proxy.remember("direct", "updates"), 0)
        self.assertEqual(proxy.update_prefix(True, "kz"), [])
        self.assertEqual(proxy.remember("vps", "updates"), 0)
        self.assertEqual(proxy.update_prefix(True, "kz"), run + ["--"])
        self.assertEqual(proxy.remember("default", "updates"), 0)
        self.assertEqual(proxy.update_prefix(True), run + ["--"])

    def test_remember_keeps_a_route_per_agent(self):
        self.main()
        self.extra("kz", 17895)
        self.assertEqual(proxy.remember("vps:kz", "codex"), 0)
        self.assertEqual(proxy.remember("ask", "browser"), 0)
        self.assertEqual(proxy.remember("direct"), 0)
        self.assertEqual(proxy.target_routes(), {"codex": "vps:kz", "browser": "ask"})
        # общий маршрут свой у каждого не трогает
        self.assertEqual(proxy.last(), "direct")
        self.assertEqual(proxy.remember("default", "browser"), 0)
        self.assertEqual(proxy.target_routes(), {"codex": "vps:kz"})
        self.assertEqual(proxy.remember("vps:kz", "printer"), 2)
        self.assertEqual(proxy.remember("vps:gone", "codex"), 2)
        self.assertEqual(proxy.remember("default"), 2)
        # подписку убрали: ее агент идет по общему маршруту
        Path(proxy.ROUTES).write_text(json.dumps({"codex": "vps:gone", "claude": "nonsense", "agy": "direct"}))
        self.assertEqual(proxy.target_routes(), {"agy": "direct"})

    def test_remember_command_takes_an_agent(self):
        self.main()
        self.extra("kz", 17895)
        self.assertEqual(proxy.main(["remember", "vps:kz", "--agent", "codex"]), 0)
        self.assertEqual(proxy.target_routes(), {"codex": "vps:kz"})
        self.assertEqual(proxy.main(["remember", "default", "--agent", "codex"]), 0)
        self.assertEqual(proxy.target_routes(), {})

    def test_remove_refuses_while_sessions_use_it(self):
        self.main()
        self.extra("home", 17895)
        with patch.object(proxy, "held_subs", return_value={"home"}), \
                patch.object(proxy, "in_session", return_value=False):
            self.assertEqual(proxy.remove_sub("home"), 1)
        self.assertIn("home", proxy.extra_subs())
        with patch.object(proxy, "held_subs", return_value=set()), \
                patch.object(proxy, "in_session", return_value=False), \
                patch.object(proxy, "read_pid", return_value=None):
            self.assertEqual(proxy.remove_sub("home"), 0)
        self.assertEqual(proxy.extra_subs(), {})
        self.assertFalse(os.path.exists(proxy.subs_meta()))
        self.assertNotIn("in-main", self.config())


class AppState(Folder):
    def test_app_state_lists_subscriptions_and_the_default(self):
        import app_state
        self.main("KZ")
        self.extra("home", 17895, "KZ")
        self.extra("se", 17896, "SE")
        os.makedirs(proxy.STATE)
        Path(proxy.exit_file("se")).write_text(json.dumps({"loc": "se"}))
        proxy.remember("vps:se")
        with patch.object(proxy, "read_pid", return_value=None):
            out = app_state.proxy_state()
        self.assertEqual(out["defaultRoute"], "proxy")
        self.assertEqual(out["defaultSubscription"], "se")
        self.assertEqual([(s["name"], s["inCascade"]) for s in out["subscriptions"]],
                         [("main", True), ("home", True), ("se", False)])
        self.assertEqual(out["subscriptions"][2]["exit"], "SE")

    def test_app_state_reports_where_the_cascade_is_now(self):
        import app_state
        self.main()
        self.extra("home", 17895)
        with patch.object(proxy, "read_pid", return_value=1), patch.object(proxy, "listening", return_value=True), \
                patch.object(proxy, "node_info", return_value={"node": "se-1", "proto": "vless", "sub": "home"}):
            self.assertEqual(app_state.proxy_state()["current"], "home")
        with patch.object(proxy, "read_pid", return_value=None):
            self.assertIsNone(app_state.proxy_state()["current"])

    def test_ask_every_time_is_its_own_route(self):
        import app_state
        self.main()
        self.extra("home", 17895)
        self.assertEqual(proxy.remember("ask"), 0)
        self.assertEqual(proxy.last(), "ask")
        with patch.object(proxy, "read_pid", return_value=None):
            out = app_state.proxy_state()
        self.assertEqual(out["defaultRoute"], "ask")
        self.assertIsNone(out["defaultSubscription"])

    def test_menu_in_ask_mode_starts_on_the_cascade_and_keeps_asking(self):
        self.main()
        self.extra("home", 17895)
        proxy.remember("ask")

        class Screen:
            def __init__(self):
                self.defaults = []

            def pick(self, items, title=None, default=0, describe=None, start=0):
                self.defaults.append(default)
                return len(items) - 1  # только home

        screen = Screen()
        with patch.object(open_flow, "proxy_ready", return_value=True), \
                patch.object(open_flow, "proxy_subs", return_value=(["main", "home"], ["main", "home"])):
            state = open_flow.flow(screen, dir="/tmp", ask_session=False, mode="normal")
        self.assertEqual(state["net"], "vps:home")
        # курсор стоял на "по очереди", а выбор не запомнился: в следующий раз меню спросит снова
        self.assertEqual(screen.defaults, [1])
        self.assertEqual(proxy.last(), "ask")

    def test_one_subscription_is_listed_without_a_default(self):
        import app_state
        self.main()
        with patch.object(proxy, "read_pid", return_value=None):
            out = app_state.proxy_state()
        self.assertEqual([s["name"] for s in out["subscriptions"]], ["main"])
        self.assertIsNone(out["defaultSubscription"])


class Launch(unittest.TestCase):
    def test_menu_offers_each_subscription(self):
        keys = [k for k, _, _ in open_flow.network_options("claude", ["main", "home"], ["main"])]
        self.assertEqual(keys, ["direct", "vps", "vps:main", "vps:home"])
        keys = [k for k, _, _ in open_flow.network_options("claude", ["main"], ["main"])]
        self.assertEqual(keys, ["direct", "vps"])

    def test_command_passes_the_subscription(self):
        state = {"dir": "/tmp", "mode": "normal", "net": "vps:home", "sid": "new"}
        self.assertEqual(open_flow.command(state), ["/tmp", "-n", "--proxy=home", "--new"])

    def test_empty_subscription_name_is_an_error(self):
        with patch.object(proxy, "configured", return_value=True), \
                patch.object(proxy, "sub_names", return_value=["main"]):
            for arg in ("--proxy=", "-x=", "--via="):
                with self.subTest(arg=arg), self.assertRaises(ValueError):
                    harness_launch.via_args([arg, "proj"])

    def test_codex_takes_x_with_a_known_name(self):
        with patch.object(proxy, "configured", return_value=True), \
                patch.object(proxy, "sub_names", return_value=["main", "home"]):
            self.assertEqual(harness_launch.via_args(["-x", "home", "proj"]), ["--via=home", "proj"])
            self.assertEqual(harness_launch.via_args(["-x", "proj"]), ["-x", "proj"])
            self.assertEqual(harness_launch.via_args(["--proxy=home"]), ["--via=home"])
            args, _ = codex_harness.launch_args(["proj", "-x", "home"])
        self.assertEqual(args.net, "vps:home")

    def test_host_open_keeps_the_subscription(self):
        cmd = claude_open.host_open_command(["proj", "--proxy=home", "--", "hi"])
        self.assertIn("--proxy=home", cmd)
        self.assertNotIn("-x", cmd)
        with self.assertRaises(ValueError):
            claude_open.host_open_command(["proj", "--proxy=../x"])


class RestartJob(unittest.TestCase):
    SID = "11111111-1111-4111-8111-111111111111"

    def test_job_keeps_the_subscription(self):
        with tempfile.TemporaryDirectory() as cwd:
            job = restart_job.claude_job(cwd, "restart", self.SID, proxy="home")
            run = restart_job.steps(job)[-1][0]
            self.assertEqual(run[run.index("run"):run.index("--") + 1], ["run", "--claude", "--via", "home", "--no-strict", "--"])
            codex = restart_job.steps(restart_job.codex_job(cwd, self.SID, proxy="home"))[0][0]
            self.assertEqual(codex[-2:], ["--via", "home"])
            plain = restart_job.steps(restart_job.claude_job(cwd, "restart", self.SID, proxy=True))[-1][0]
            self.assertNotIn("--via", plain)

    def test_bad_subscription_name_is_rejected(self):
        with tempfile.TemporaryDirectory() as cwd:
            for bad in ("../x", "Home", "a b", "-x"):
                with self.subTest(bad=bad), self.assertRaises(restart_job.JobError):
                    restart_job.claude_job(cwd, "restart", self.SID, proxy=bad)


if __name__ == "__main__":
    unittest.main()


class CheckUrls(unittest.TestCase):
    def test_probe_and_check_urls_from_config(self):
        from unittest.mock import patch
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
        import mnrhlib
        import proxy
        conf = os.path.join(tempfile.mkdtemp(prefix="cm-proxy-urls-"), "config")
        with patch.object(mnrhlib, "CONFIG", conf):
            self.assertEqual((proxy.check_url(), proxy.probe_url()), (proxy.CHECK_URL, proxy.PROBE_URL))
            with open(conf, "w") as f:
                f.write("proxy_check_url=https://example.com/cdn-cgi/trace\nproxy_probe_url=not a url\n")
            self.assertEqual(proxy.check_url(), "https://example.com/cdn-cgi/trace")
            self.assertEqual(proxy.probe_url(), proxy.PROBE_URL)
            with open(conf, "w") as f:
                f.write("proxy_probe_url=https://example.com/ok\n")
            text = proxy.render_config(17890, "DE", "", {"main": {"port": 17892}, "home": {"port": 17893}})
            self.assertNotIn("gstatic", text)
            self.assertEqual(text.count("url: https://example.com/ok"), 5)
