-- Только для изолированной тестовой БД после schema.sql. psql -v ON_ERROR_STOP=1.
BEGIN;
SET LOCAL search_path=awf,public;
CREATE ROLE awf_probe NOLOGIN NOBYPASSRLS;
GRANT USAGE ON SCHEMA awf TO awf_probe;
GRANT SELECT, INSERT, UPDATE ON services,resources,resource_services,customers,appointments TO awf_probe;
INSERT INTO organizations (id,name,timezone) VALUES
 ('00000000-0000-4000-8000-000000000001','Авто','Asia/Krasnoyarsk'),
 ('00000000-0000-4000-8000-000000000002','Салон','Europe/Moscow');
SET LOCAL ROLE awf_probe;
DO $$
DECLARE
 a uuid := '00000000-0000-4000-8000-000000000001';
 b uuid := '00000000-0000-4000-8000-000000000002';
 s uuid := gen_random_uuid();
 r uuid := gen_random_uuid();
 c uuid := gen_random_uuid();
 k uuid := gen_random_uuid();
 t timestamptz := '2030-07-12T10:00:00+07';
BEGIN
 PERFORM set_config('awf.org',a::text,true);
 INSERT INTO services(organization_id,id,name,price_minor,duration_min) VALUES(a,s,'Масло',150000,45);
 INSERT INTO resources(organization_id,id,name) VALUES(a,r,'Пост');
 INSERT INTO resource_services(organization_id,service_id,resource_id) VALUES(a,s,r);
 INSERT INTO customers(organization_id,id,name) VALUES(a,c,'Тест');
 PERFORM set_config('awf.org','',true);
 IF EXISTS(SELECT FROM services) THEN RAISE EXCEPTION 'missing tenant leaked'; END IF;
 PERFORM set_config('awf.org',b::text,true);
 IF EXISTS(SELECT FROM services) THEN RAISE EXCEPTION 'cross-read'; END IF;
 BEGIN
   INSERT INTO resources(organization_id,name) VALUES(a,'Подмена');
   RAISE EXCEPTION 'cross-write';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 INSERT INTO resources(organization_id,id,name) VALUES(b,r,'Мастер');
 BEGIN
   INSERT INTO resource_services(organization_id,service_id,resource_id) VALUES(b,s,r);
   RAISE EXCEPTION 'cross-fk';
 EXCEPTION WHEN foreign_key_violation THEN NULL;
 END;
 PERFORM set_config('awf.org',a::text,true);
 INSERT INTO appointments(organization_id,service_id,resource_id,customer_id,status,starts_at,ends_at,blocked_until,price_minor,currency,service_name,timezone,command_id)
 SELECT a,s,r,c,'confirmed',t+d,t+d+interval '45 min',t+d+interval '45 min',150000,'RUB','Масло','Asia/Krasnoyarsk',CASE WHEN d=interval '0' THEN k ELSE gen_random_uuid() END
 FROM unnest(ARRAY[interval '0',interval '45 min']) d;
 BEGIN
   INSERT INTO appointments(organization_id,service_id,resource_id,customer_id,status,starts_at,ends_at,blocked_until,price_minor,currency,service_name,timezone,command_id)
   VALUES(a,s,r,c,'confirmed',t+interval '3 h',t+interval '4 h',t+interval '4 h',150000,'RUB','Масло','Asia/Krasnoyarsk',k);
   RAISE EXCEPTION 'duplicate command';
 EXCEPTION WHEN unique_violation THEN NULL;
 END;
 BEGIN
   UPDATE appointments SET blocked_until=ends_at+interval '1 min' WHERE command_id=k;
   RAISE EXCEPTION 'overlap';
 EXCEPTION WHEN exclusion_violation THEN NULL;
 END;
 UPDATE appointments SET status='cancelled' WHERE command_id=k;
 UPDATE appointments SET starts_at=t WHERE status='confirmed';
 IF (SELECT count(*) FROM appointments WHERE status='confirmed')<>1 THEN RAISE EXCEPTION 'cancel'; END IF;
 RAISE NOTICE 'OK: fail closed, RLS read/write, FK, adjacent, duplicate, overlap, cancellation';
END $$;
ROLLBACK;
