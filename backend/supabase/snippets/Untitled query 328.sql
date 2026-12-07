insert into public.agencies (name, country_code, time_zone)
values ('Test Agency A', 'GB', 'Europe/London') returning id;