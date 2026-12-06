select tablename, rowsecurity from pg_tables
where schemaname in ('public','private') order by 1;