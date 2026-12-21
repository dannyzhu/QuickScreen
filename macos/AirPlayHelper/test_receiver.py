"""Integration tests for the optional AirPlay receiver using only synthetic data."""
import http.client, plistlib, uuid, pathlib, socket, subprocess, unittest, selectors

HELPER = pathlib.Path(__file__).parent / "build" / "quickscreen-airplay"

class ServiceTests(unittest.TestCase):
    def setUp(self):
        self.service = subprocess.Popen(
            [HELPER, "QuickScreen Local Test", "02:23:45:67:89:AF"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        self.addCleanup(self.stop)
        event, data = self.event()
        self.assertEqual(event, b"R")
        self.port = int(data)

    def stop(self):
        self.service.stdin.close()
        try:
            self.service.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.service.kill()
            self.service.wait()
            raise
        finally:
            self.service.stdout.close()

    def event(self):
        def read(n):
            data = bytearray()
            with selectors.DefaultSelector() as ready:
                ready.register(self.service.stdout, selectors.EVENT_READ)
                while len(data) < n:
                    self.assertTrue(ready.select(3), "Timed out reading event")
                    piece = self.service.stdout.read(n-len(data))
                    self.assertTrue(piece)
                    data.extend(piece)
            return bytes(data)
        kind = read(1)
        return kind, read(int.from_bytes(read(4), "big"))

    def test_screen_sender_can_read_device_info(self):
        with socket.create_connection(("127.0.0.1", self.port), timeout=3) as client:
            client.sendall(b"GET /info RTSP/1.0\r\nCSeq: 1\r\n\r\n")
            with client.makefile("rb") as stream:
                self.assertIn(b"RTSP/1.0 200", stream.readline())
                headers = http.client.parse_headers(stream)
                info = plistlib.loads(stream.read(int(headers["Content-Length"])))
                self.assertTrue(-144 <= info["initialVolume"] <= 0)
                display = info["displays"][0]
                self.assertEqual((display["width"], display["height"], display["maxFPS"]), (1920,1080,60))

    def reverse(self, session):
        channel = socket.create_connection(("127.0.0.1", self.port), timeout=2)
        self.addCleanup(channel.close)
        channel.sendall((
            f"POST /reverse HTTP/1.1\r\nHost: localhost:{self.port}\r\n"
            f"X-Apple-Session-ID: {session}\r\nX-Apple-Purpose: event\r\n"
            "Connection: Upgrade\r\nUpgrade: PTTH/1.0\r\nContent-Length: 0\r\n\r\n").encode())
        with channel.makefile("rb") as reply:
            self.assertIn(b"101 Switching Protocols", reply.readline())
            self.assertEqual(http.client.parse_headers(reply).get("Upgrade"), "PTTH/1.0")
        return channel

    def http(self, action, session, body=None, *, expected=None):
        headers = {"X-Apple-Session-ID": session} if session else {"Host": f"localhost:{self.port}"}
        if body:
            headers["Content-Type"] = "application/x-apple-binary-plist"
            body = plistlib.dumps(body, fmt=plistlib.FMT_BINARY)
        client = http.client.HTTPConnection("127.0.0.1", self.port, timeout=2)
        try:
            client.request("POST" if body else "GET", action, body, headers)
            response = client.getresponse()
            if expected is not None:
                self.assertEqual(response.status, expected)
            data = response.read() if response.length else None
            return data
        finally:
            client.close()

    def test_fcup_delivers_reordered_master_and_all_renditions(self):
        # Simulate a phone whose playback ID differs from its original PTTH ID.
        channel = self.reverse(str(uuid.uuid4()))
        session = str(uuid.uuid4())
        prefix = "mlhls://fixture.invalid"
        local = f"http://localhost:{self.port}"
        variants = {
            "low": "BANDWIDTH=400000,RESOLUTION=640x360,CODECS=\"avc1.4d4020\"",
            "uhd": "BANDWIDTH=8400000,RESOLUTION=3840x2160,CODECS=\"hvc1.1.6.L153.90\"",
            "hd": "BANDWIDTH=2800000,RESOLUTION=1280x720,CODECS=\"avc1.4d401f\"",
            "full": "BANDWIDTH=5100000,RESOLUTION=1920x1080,CODECS=\"avc1.64002a\"",
        }
        def master(base, order):
            tracks = (
                '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English",LANGUAGE="en",'
                f'URI="{base}/audio.m3u8",DEFAULT=YES,AUTOSELECT=YES\n'
                '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English",LANGUAGE="en",'
                f'URI="{base}/english.m3u8",DEFAULT=NO,AUTOSELECT=NO\n'
                '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="Chinese",LANGUAGE="zh",'
                f'URI="{base}/chinese.m3u8",DEFAULT=NO,AUTOSELECT=NO\n')
            return "#EXTM3U\n#EXT-X-VERSION:7\n" + tracks + "".join(
                f'#EXT-X-STREAM-INF:{variants[name]},AUDIO="a",SUBTITLES="s"\n{base}/{name}.m3u8\n'
                for name in order)

        # Segment links are test markers only. Never follow a playlist URL.
        def media(name, condensed):
            base = f"https://segments.invalid/{name}"
            return ("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:6\n"
                    f'#YT-EXT-CONDENSED-URL:BASE-URI="{base}",PARAMS="sq,itag",PREFIX="s/"\n'
                    "#EXTINF:6.0,\n" + ("s/0/12" if condensed else f"{base}/sq/0/itag/12") +
                    "\n#EXT-X-ENDLIST\n")

        sources = {"/master.m3u8": master(prefix, variants)}
        tracks = ["audio", "english", "chinese"]
        sources.update({f"/{name}.m3u8": media(name, True) for name in [*tracks, *variants]})
        self.http("/play", session, {
            "uuid": str(uuid.uuid4()), "Content-Location": prefix + "/master.m3u8",
            "clientProcName": "YouTube", "Start-Position-Seconds": 2.5,
        }, expected=200)
        seen = set()
        with channel.makefile("rb") as event:
            for path, playlist in sources.items():
                self.assertEqual(event.readline(), b"POST /event HTTP/1.1\r\n")
                headers = http.client.parse_headers(event)
                self.assertEqual(headers.get("X-Apple-Session-ID"), session)
                request = plistlib.loads(event.read(int(headers["Content-Length"])))
                self.assertEqual(request["type"], "unhandledURLRequest")
                params = request["request"]
                self.assertEqual(params["FCUP_Response_URL"], prefix + path)
                request_id = params["FCUP_Response_RequestID"]
                self.assertNotIn(request_id, seen)
                seen.add(request_id)
                channel.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
                self.http("/action", session, {
                    "type": "unhandledURLResponse",
                    "params": {"FCUP_Response_RequestID": request_id, "FCUP_Response_StatusCode": 200,
                               "FCUP_Response_URL": prefix + path, "FCUP_Response_Data": playlist.encode()},
                }, expected=200)

        self.assertEqual(self.event(), (b"U", (local + "/master.m3u8").encode()))
        self.assertEqual(self.event(), (b"S", b"2.5"))
        order = ["full", "low", "uhd", "hd"]
        self.assertEqual(self.http("/master.m3u8", None, expected=200), master(local, order).encode())
        for name in [*tracks, *order]:
            self.assertEqual(self.http(f"/{name}.m3u8", None, expected=200), media(name, False).encode())
        # A 1-second grace period must not hide a spurious end from a child GET.
        with selectors.DefaultSelector() as ready:
            ready.register(self.service.stdout, selectors.EVENT_READ)
            self.assertFalse(ready.select(1.2))
        channel.close()
        self.assertEqual(self.event(), (b"E", b""))
        self.assertIsNone(self.service.poll())

    def test_reverse_disconnect_only_stops_current_phone(self):
        session = str(uuid.uuid4())
        first = self.reverse(session)
        source = "https://example.invalid/movie.mp4"
        self.http("/play", session, {"uuid": str(uuid.uuid4()), "Content-Location": source})
        self.assertEqual(self.event(), (b"U", source.encode()))
        replacement = self.reverse(session)
        first.close()
        self.http("/playback-info", session)
        self.http("/master.m3u8", None)
        with selectors.DefaultSelector() as ready:
            ready.register(self.service.stdout, selectors.EVENT_READ)
            self.assertFalse(ready.select(1.5), "Child or superseded socket stopped playback")
        replacement.close()
        self.assertEqual(self.event(), (b"E", b""))

    def test_reverse_can_reconnect_during_grace_window(self):
        session = str(uuid.uuid4())
        channel = self.reverse(session)
        source = "https://example.invalid/movie.mp4"
        self.http("/play", session, {"uuid": str(uuid.uuid4()), "Content-Location": source})
        self.assertEqual(self.event(), (b"U", source.encode()))
        channel.close()
        with selectors.DefaultSelector() as ready:
            ready.register(self.service.stdout, selectors.EVENT_READ)
            self.assertFalse(ready.select(0.20))
            channel = self.reverse(session)
            self.assertFalse(ready.select(1.15))
        channel.close()
        self.assertEqual(self.event(), (b"E", b""))

    def test_unrelated_channel_does_not_own_direct_playback(self):
        channel = self.reverse(str(uuid.uuid4()))
        source = "https://example.invalid/movie.mp4"
        self.http("/play", str(uuid.uuid4()), {"uuid": str(uuid.uuid4()), "Content-Location": source})
        self.assertEqual(self.event(), (b"U", source.encode()))
        channel.close()
        with selectors.DefaultSelector() as ready:
            ready.register(self.service.stdout, selectors.EVENT_READ)
            self.assertFalse(ready.select(1.15))

    def test_url_and_remote_controls(self):
        client = http.client.HTTPConnection("127.0.0.1", self.port, timeout=2)
        self.addCleanup(client.close)
        headers = {"X-Apple-Session-ID": str(uuid.uuid4()), "Content-Type": "application/x-apple-binary-plist"}
        def post(path, data=b""):
            client.request("POST", path, data, headers)
            response = client.getresponse()
            if response.length: response.read()
            response.close()
            client.close()
            self.assertEqual(response.status, 200)

        source = "https://example.invalid/movie.mp4"
        post("/play", plistlib.dumps({"uuid": str(uuid.uuid4()), "Content-Location": source},
                                    fmt=plistlib.FMT_BINARY))
        self.assertEqual(self.event(), (b"U", source.encode()))
        post("/rate?value=0.000000")
        self.assertEqual(self.event(), (b"T", b"0"))
        post("/scrub?position=8.500000")
        self.assertEqual(self.event(), (b"S", b"8.5"))
        post("/stop")
        self.assertEqual(self.event(), (b"E", b""))

    def test_announced_port_answers_rtsp_and_quits_on_parent_exit(self):
        with socket.create_connection(("127.0.0.1", self.port), timeout=3) as client:
            client.sendall(b"OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n")
            self.assertIn(b"RTSP/1.0 200", client.recv(4096))
        self.service.stdin.close()
        self.assertEqual(self.service.wait(timeout=3), 0)
        with self.assertRaises(ConnectionRefusedError):
            socket.create_connection(("127.0.0.1", self.port), timeout=1)

if __name__ == "__main__":
    unittest.main()
