import http.server

posts = 0


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, body):
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/count":
            self.reply(str(posts))
        else:
            self.reply('{"hello":"http"}')

    def do_POST(self):
        global posts
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        posts += 1
        self.reply("{}")

    def log_message(self, *args):
        pass


http.server.HTTPServer(("", 18090), Handler).serve_forever()
