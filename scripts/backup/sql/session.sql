begin isolation level repeatable read read only;
\if :{?snapshot}
set transaction snapshot :'snapshot';
\endif
set local timezone = 'UTC';
set local extra_float_digits = 1;
set local search_path = '';
set local intervalstyle = 'postgres';
set local datestyle = 'ISO, MDY';
set local bytea_output = 'hex';
-- The manifest hashes every table, which outlasts any fixed limit on a large ledger.
set local statement_timeout = 0;
