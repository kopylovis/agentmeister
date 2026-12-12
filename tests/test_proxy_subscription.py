import base64
import io
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import proxy as p  # noqa: E402

LINKS = (b"vless://uuid@kz.example.net:443?security=reality#KZ\n"
         b"hysteria2://pass@kz2.example.net:8443/?sni=x#KZ2\n")
YAML = b"proxies:\n- name: kz\n  type: vless\n  server: kz.example.net\n  port: 443\n"
PORTAL = b"<html><body><a href=\"https://login.example.net/\">Log in to Wi-Fi</a></body></html>"


class Valid(unittest.TestCase):
    def test_accepts_links_base64_and_yaml(self):
        for raw in (LINKS, base64.b64encode(LINKS), base64.urlsafe_b64encode(LINKS).rstrip(b"="), YAML,
                    b"proxies: [{name: kz, type: ss, server: 1.2.3.4, port: 1}]\n"):
            with self.subTest(raw=raw[:30]):
                self.assertTrue(p.subscription_ok(raw))

    def test_rejects_pages_and_empty_answers(self):
        for raw in (PORTAL, b"", b"   \n", b"null", b"{\"error\": \"expired\"}", base64.b64encode(b"nothing here"),
                    b"proxies: []\n", b"https://example.net/sub\n"):
            with self.subTest(raw=raw[:30]):
                self.assertFalse(p.subscription_ok(raw))


class Refresh(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.url = os.path.join(self.tmp, "subscription.url")
        self.file = os.path.join(self.tmp, "subscription.txt")
        with open(self.url, "w") as f:
            f.write("https://sub.example.net/x")

    def refresh(self, body, code=0):
        answer = subprocess.CompletedProcess([], code, body, b"")
        err = io.StringIO()
        with patch.multiple(p, SUB_URL=self.url, SUB_FILE=self.file), \
                patch.object(p, "physical_interface", return_value=None), \
                patch.object(p.subprocess, "run", return_value=answer), redirect_stderr(err):
            return p.refresh_subscription(), err.getvalue()

    def test_good_answer_replaces_the_copy(self):
        self.assertEqual(self.refresh(LINKS), (True, ""))
        with open(self.file, "rb") as f:
            self.assertEqual(f.read(), LINKS)

    def test_captive_portal_keeps_the_last_good_copy(self):
        with open(self.file, "wb") as f:
            f.write(YAML)
        ok, err = self.refresh(PORTAL)
        self.assertFalse(ok)
        self.assertIn("без серверов", err)
        with open(self.file, "rb") as f:
            self.assertEqual(f.read(), YAML)

    def test_bad_answer_without_a_copy_is_an_error(self):
        with self.assertRaises(p.ProxyError):
            self.refresh(PORTAL)
        self.assertFalse(os.path.exists(self.file))


if __name__ == "__main__":
    unittest.main()


class Upstream(unittest.TestCase):
    def test_accepts_socks_and_http_with_a_port_only(self):
        for good in ("socks5://127.0.0.1:1080", "socks5h://u:p@proxy.corp:1080", "http://proxy.corp:3128",
                     "https://proxy.corp:443/"):
            self.assertEqual(p.upstream_url(good), good)
        for bad in ("socks5://127.0.0.1", "ftp://x:21", "http://proxy.corp:3128/sub/abc", "vless://x@y:443",
                    "https://sub.example.net/x?token=1", "nonsense"):
            self.assertIsNone(p.upstream_url(bad), bad)

    def test_yaml_with_credentials_tls_and_interface(self):
        with patch.object(p, "route_interface", return_value="utun4"):
            text = p.upstream_yaml("https://me%40corp:p%3Ass@proxy.corp:8443")
        self.assertIn("    type: http\n    server: \"proxy.corp\"\n    port: 8443\n    tls: true\n", text)
        self.assertIn('    username: "me@corp"\n    password: "p:ss"\n    interface-name: utun4\n', text)
        self.assertTrue(p.subscription_ok(text.encode()))

    def test_ssh_server_with_a_key_and_pinned_host_key(self):
        for good in ("ssh://root@vps.example.com", "ssh://root@vps.example.com:2222?key=~/.ssh/vps",
                     "ssh://u:pw@10.0.0.5"):
            self.assertEqual(p.upstream_url(good), good)
        for bad in ("ssh://vps.example.com", "ssh://root@vps.example.com/x", "ssh://root@h?key=a&key=b",
                    "ssh://root@h?token=1"):
            self.assertIsNone(p.upstream_url(bad), bad)
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, ".ssh"))
            key = os.path.join(home, ".ssh", "id_ed25519")
            with open(key, "w") as f:
                f.write("-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n")
            known = subprocess.CompletedProcess([], 0, stdout="# Host vps.example.com found: line 3\n"
                                                "vps.example.com ssh-ed25519 AAAAC3Nza+/x=\nvps.example.com bad\n")
            with patch.object(p, "HOME", home), patch.object(p, "route_interface", return_value=None), \
                    patch.object(p.subprocess, "run", return_value=known) as run:
                text = p.upstream_yaml("ssh://root@vps.example.com")
                self.assertEqual(run.call_args.args[0], ["ssh-keygen", "-F", "vps.example.com"])
                p.upstream_yaml("ssh://root@vps.example.com:2222")
                self.assertEqual(run.call_args.args[0], ["ssh-keygen", "-F", "[vps.example.com]:2222"])
                # пароль в адресе: ключ по умолчанию не нужен
                self.assertNotIn("private-key", p.upstream_yaml("ssh://root:pw@vps.example.com"))
            self.assertIn('    type: ssh\n    server: "vps.example.com"\n    port: 22\n', text)
            # путь, а не копия ключа: папку ключа mihomo открывает SAFE_PATHS
            self.assertIn(f'    private-key: "{os.path.realpath(key)}"\n', text)
            self.assertNotIn("BEGIN", text)
            self.assertIn('    host-key: ["ssh-ed25519 AAAAC3Nza+/x="]\n', text)
            self.assertIn('    username: "root"\n', text)
            self.assertTrue(p.subscription_ok(text.encode()))
            with patch.object(p, "HOME", home), redirect_stderr(io.StringIO()), patch("sys.stdout", io.StringIO()):
                self.assertFalse(p.ssh_ready("ssh://root@h?key=" + os.path.join(home, "missing")))
                os.remove(key)
                self.assertFalse(p.ssh_ready("ssh://root@h"))  # ни ключа, ни пароля
                with patch.object(p, "ssh_host_keys", return_value=[]):
                    self.assertTrue(p.ssh_ready("ssh://root:pw@h"))  # без known_hosts только предупреждение

    def test_mihomo_may_read_only_the_folders_of_ssh_keys_from_subscriptions(self):
        with tempfile.TemporaryDirectory() as tmp:
            keys = os.path.join(tmp, "keys")
            os.makedirs(os.path.join(tmp, "subs"))
            with open(os.path.join(tmp, "subscription.url"), "w") as f:
                f.write(f"upstream:ssh://root@vps.example.com?key={keys}/vps\n")
            with open(os.path.join(tmp, "subs", "home.url"), "w") as f:
                f.write("https://sub.example.com/x\n")
            with patch.object(p, "SUB_URL", os.path.join(tmp, "subscription.url")), patch.object(p, "CONF_DIR", tmp), \
                    patch.object(p, "extra_subs", return_value={"home": {"port": 17891}}), \
                    patch.dict(os.environ, SAFE_PATHS="/etc"):
                self.assertEqual(p.ssh_safe_paths(), [os.path.realpath(keys)])
                self.assertEqual(p.mihomo_env()["SAFE_PATHS"], os.path.realpath(keys))
                os.remove(os.path.join(tmp, "subscription.url"))
                self.assertNotIn("SAFE_PATHS", p.mihomo_env())  # чужое значение из окружения не наследуется

    def test_localhost_goes_through_lo0(self):
        self.assertEqual(p.route_interface("127.0.0.1"), "lo0")

    def test_flag_takes_the_place_of_the_link(self):
        with redirect_stderr(io.StringIO()), patch("sys.stdout", io.StringIO()):
            self.assertEqual(p.sub_options(["--upstream", "socks5://127.0.0.1:1080", "--country", "de"]),
                             (["upstream:socks5://127.0.0.1:1080"], "de", ""))
            self.assertEqual(p.sub_options(["work", "--upstream", "http://h:3128"]), (["work", "upstream:http://h:3128"], "", ""))
            self.assertIsNone(p.sub_options(["--upstream", "socks5://nohost"]))
            with patch("sys.stdin", io.StringIO("")):
                self.assertIsNone(p.sub_options(["--upstream", "-"]))  # без терминала адрес не спросить
        self.assertEqual(p.ask_url("upstream:socks5://127.0.0.1:1080", "usage"), "upstream:socks5://127.0.0.1:1080")

    def test_dash_reads_the_secret_from_stdin(self):
        # так передает приложение: ссылка и адрес не попадают в аргументы, их видно в ps
        with redirect_stderr(io.StringIO()), patch("sys.stdout", io.StringIO()):
            with patch("sys.stdin", io.StringIO("socks5://me:pw@127.0.0.1:1080\n")):
                self.assertEqual(p.sub_options(["work", "--upstream", "-"]), (["work", "upstream:socks5://me:pw@127.0.0.1:1080"], "", ""))
            with patch("sys.stdin", io.StringIO("https://sub.example.net/abc\n")):
                self.assertEqual(p.ask_url("-", "usage"), "https://sub.example.net/abc")
            with patch("sys.stdin", io.StringIO("")):
                self.assertIsNone(p.ask_url("-", "usage"))

    def test_refresh_builds_the_file_without_network(self):
        tmp = tempfile.mkdtemp()
        url, sub = os.path.join(tmp, "subscription.url"), os.path.join(tmp, "subscription.txt")
        with open(url, "w") as f:
            f.write("upstream:socks5://127.0.0.1:1080")
        with patch.multiple(p, SUB_URL=url, SUB_FILE=sub), patch.object(p.subprocess, "run") as run:
            self.assertTrue(p.refresh_subscription())
        run.assert_not_called()
        with open(sub) as f:
            text = f.read()
        self.assertIn("type: socks5", text)
        self.assertIn("interface-name: lo0", text)
