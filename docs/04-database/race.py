"""Конкурентная запись. Только изолированная БД после schema.sql. Запуск через psql."""
import os
import subprocess
import time
from uuid import uuid4

if os.environ.get("AWF_TEST_DATABASE") != "yes" or not os.environ.get("PGDATABASE"):
    raise SystemExit("Укажите PGDATABASE и AWF_TEST_DATABASE=yes для одноразовой тестовой БД")
cmd = [os.getenv("PSQL", "psql"), "-X", "-qAt", "-v", "ON_ERROR_STOP=1"]
org, resource, service, client = [str(uuid4()) for _ in range(4)]
tag = "awf_" + uuid4().hex
setup = f"""
SET search_path=awf,public;
SELECT set_config('awf.org','{org}',false);
INSERT INTO organizations(id,name,timezone) VALUES ('{org}','Тест','UTC');
INSERT INTO resources(organization_id,id,name) VALUES ('{org}','{resource}','1');
INSERT INTO services(organization_id,id,name,price_minor,duration_min) VALUES ('{org}','{service}','Тест',100,60);
INSERT INTO resource_services(organization_id,resource_id,service_id) VALUES ('{org}','{resource}','{service}');
INSERT INTO customers(organization_id,id) VALUES ('{org}','{client}');
"""
insert = f"""
BEGIN;
SET LOCAL search_path=awf,public;
SET LOCAL statement_timeout='15s';
SET LOCAL awf.org='{org}';
INSERT INTO appointments(organization_id,service_id,resource_id,customer_id,status,starts_at,ends_at,blocked_until,price_minor,currency,service_name,timezone,command_id)
VALUES ('{org}','{service}','{resource}','{client}','confirmed','2030-07-12 10:00Z','2030-07-12 11:00Z','2030-07-12 11:00Z',100,'RUB','Тест','UTC',gen_random_uuid());
"""

def query(sql):
    return subprocess.check_output(cmd + ["-c", sql], text=True).strip()

query(setup)
with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as first:
    try:
        first.stdin.write(insert + "SELECT 'locked';\n")
        first.stdin.flush()
        if first.stdout.readline().strip() != "locked":
            raise RuntimeError("Первый INSERT не завершился")
        with subprocess.Popen(cmd + ["-v", "VERBOSITY=verbose", "-c", insert + "COMMIT;"],
                              env={**os.environ, "PGAPPNAME": tag},
                              stderr=subprocess.PIPE, text=True) as second:
            try:
                deadline = time.monotonic() + 8
                while query(f"SELECT count(*) FROM pg_stat_activity WHERE application_name='{tag}' AND wait_event_type='Lock'") != "1":
                    if time.monotonic() > deadline or second.poll() is not None:
                        raise RuntimeError("Второе соединение не ожидало блокировку")
                    time.sleep(0.05)
                first.stdin.write("COMMIT;\n")
                first.stdin.close()
                if first.wait(timeout=5) != 0:
                    raise RuntimeError("Первый COMMIT не прошёл")
                _, error = second.communicate(timeout=5)
                if second.returncode == 0 or "23P01" not in error:
                    raise RuntimeError(f"Ожидался конфликт GiST: {error}")
            finally:
                if second.poll() is None:
                    second.kill()
    finally:
        if first.poll() is None:
            first.kill()
if query(f"SET awf.org='{org}'; SELECT count(*) FROM awf.appointments WHERE organization_id='{org}'") != "1":
    raise RuntimeError("Нарушена единственность записи")
print("OK: два соединения, ожидание блокировки, один COMMIT, один 23P01")
