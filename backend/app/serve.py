import json
import logging
import os
import uvicorn


class SafeLog(logging.Formatter):
    """Only known, structured application events leave this process."""
    def format(self, record):
        event = {"level": record.levelname, "source": record.name}
        if record.name == "wristcards":
            event.update(json.loads(record.getMessage()))
        elif record.exc_info:
            event["type"] = record.exc_info[0].__name__
        return json.dumps(event)


if __name__ == "__main__":
    os.umask(0o077)
    handler = logging.StreamHandler()
    handler.setFormatter(SafeLog())
    logging.basicConfig(handlers=[handler], level=logging.INFO, force=True)
    uvicorn.run("app.main:app", host="0.0.0.0", port=8765, workers=1,
                log_config=None, access_log=False, proxy_headers=False,
                limit_concurrency=32, timeout_keep_alive=5)
