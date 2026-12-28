from flask import Flask, jsonify

app = Flask(__name__)
VERSION = "v2"
healthy = True

@app.get("/")
def index():
    return jsonify(version=VERSION)

@app.get("/health")
def health():
    if healthy:
        return jsonify(status="ok", version=VERSION), 200
    return jsonify(status="fail", version=VERSION), 503

@app.get("/fail")
def fail():
    global healthy
    healthy = False
    return jsonify(status="broken", version=VERSION)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
