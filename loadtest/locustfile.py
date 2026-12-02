from datetime import datetime, timezone
from random import randint

from locust import FastHttpUser, constant_pacing, task

INGRESS_HOST = "highload.local"


class MetricsUser(FastHttpUser):
    wait_time = constant_pacing(0.02)

    def on_start(self):
        self.sequence = randint(0, 19)

    @task
    def ingest_metric(self):
        self.sequence += 1
        is_anomaly = self.sequence % 20 == 0
        payload = {
            "tenant": "locust-load",
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "cpu": 25,
            "rps": 500 if is_anomaly else 100,
        }

        with self.client.post(
            "/ingest",
            json=payload,
            headers={"Host": INGRESS_HOST},
            name="POST /ingest",
            catch_response=True,
        ) as response:
            if response.status_code != 200:
                response.failure(f"unexpected status {response.status_code}")
                return

            if not response.json().get("analytics_accepted"):
                response.failure("analytics dropped the metric")
                return

            response.success()
