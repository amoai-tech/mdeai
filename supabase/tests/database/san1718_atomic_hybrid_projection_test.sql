-- SAN-1718: test the actual canonical ranking/projection functions under
-- the existing RLS policies. All fixtures and phase changes roll back.
begin;
select plan(13);
update public.rental_runtime_settings set phase='development' where singleton;

insert into auth.users (id, email) values
 ('17180000-0000-4000-8000-000000009001','san1718-owner@example.invalid'),
 ('17180000-0000-4000-8000-000000009002','san1718-other@example.invalid');

-- More global semantic hits than the old maximum 50-candidate shortlist.
insert into public.apartments (id,title,neighborhood,city,status)
select ('17180000-0000-4000-8000-' || lpad(g::text,12,'0'))::uuid,
 'Global distractor ' || g,'SAN1718 Elsewhere','Medellín','pending'
from generate_series(1,60) g;
insert into public.listing_embeddings(listing_id,embedding,content_hash)
select id, (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,
 md5(id::text)
from public.apartments where neighborhood='SAN1718 Elsewhere';

insert into public.apartments(id,title,neighborhood,city,status,price_monthly,
 price_daily,currency,latitude,longitude,source_url)
values
 ('17180000-0000-4000-8000-000000000101','Local quiet home','SAN1718 Laureles','Medellín','pending',2400000,null,'COP',6.24,-75.59,'https://example.invalid/a'),
 ('17180000-0000-4000-8000-000000000102','Local terrace home','SAN1718 Laureles','Medellín','inactive',2500000,120000,'COP',6.25,-75.60,'https://example.invalid/b');
insert into public.listing_embeddings(listing_id,embedding,content_hash) values
 ('17180000-0000-4000-8000-000000000101',(array[0.0,1.0]::real[] || array_fill(0.0::real,array[766]))::vector,md5('san1718-local-a')),
 ('17180000-0000-4000-8000-000000000102',(array[0.5,1.0]::real[] || array_fill(0.0::real,array[766]))::vector,md5('san1718-local-b'));

insert into public.apartments(id,title,neighborhood,city,status,metadata,created_by)
values ('17180000-0000-4000-8000-000000000103','Zzsan1718secret private home','SAN1718 Private','Medellín','pending',
 '{"visibility":"private"}','17180000-0000-4000-8000-000000009001');

insert into public.events(id,name,description,event_start_time,event_type,status,city,ticket_price_min,currency,latitude,longitude)
values ('17180000-0000-4000-8000-000000000201','Zzsan1718salsa night','Live music',now()+interval '3 days','music','published','Medellín',35000,'COP',6.23,-75.57);
insert into public.event_embeddings(event_id,embedding,content_hash)
values ('17180000-0000-4000-8000-000000000201',(array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,md5('san1718-event'));

select ok(
 not (select prosecdef from pg_proc where oid='public.mde_hybrid_search_listings(text,vector,integer,text)'::regprocedure)
 and not (select prosecdef from pg_proc where oid='public.mde_hybrid_search_events(text,vector,integer)'::regprocedure)
 and not (select prosecdef from pg_proc where oid='private.mde_rank_listings(text,vector,integer,double precision,double precision,integer,text)'::regprocedure),
 'ranking and projections are invoker functions');
select ok(
 not has_function_privilege('anon','public.mde_hybrid_search_listings(text,vector,integer,text)','execute')
 and not has_function_privilege('anon','public.mde_hybrid_search_events(text,vector,integer)','execute')
 and has_function_privilege('authenticated','public.mde_hybrid_search_listings(text,vector,integer,text)','execute')
 and has_function_privilege('authenticated','public.mde_hybrid_search_events(text,vector,integer)','execute'),
 'new projections require authenticated role');

set local role authenticated;
select set_config('request.jwt.claims','{"sub":"17180000-0000-4000-8000-000000009002","role":"authenticated"}',true);
select is((select count(*)::int from public.hybrid_search_listings('zzsan1718nomatch',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,50)
 where neighborhood='SAN1718 Laureles'),0,'global shortlist misses both lower-ranked local semantic matches');
select is((select array_agg(id order by similarity desc,id) from public.mde_hybrid_search_listings('zzsan1718nomatch',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2,'SAN1718 Laureles')),
 array['17180000-0000-4000-8000-000000000102'::uuid,'17180000-0000-4000-8000-000000000101'::uuid],
 'filter before ranking returns both neighborhood matches in semantic order');
select ok(exists(select 1 from public.mde_hybrid_search_listings('zzsan1718nomatch',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2,'SAN1718 Laureles')
 where id='17180000-0000-4000-8000-000000000102' and price_monthly=2500000
 and price_daily=120000 and currency='COP' and latitude=6.25 and longitude=-75.60
 and source_url='https://example.invalid/b'),
 'ranked rental includes canonical price currency coordinates and source');
select ok(exists(select 1 from public.mde_hybrid_search_listings('zzsan1718nomatch',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2,'SAN1718 Laureles')
 where id='17180000-0000-4000-8000-000000000101' and price_daily is null),
 'missing daily price remains null');
select is((select count(*)::int from public.mde_hybrid_search_listings('zzsan1718nomatch',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2,'SAN1718 Missing')),0,
 'empty neighborhood does not leak global matches');
select is((select count(*)::int from public.mde_hybrid_search_listings('zzsan1718secret',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2,'SAN1718 Private')),0,
 'other actor cannot search private listing');
select ok(exists(select 1 from public.mde_hybrid_search_events('zzsan1718salsa',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,5)
 where id='17180000-0000-4000-8000-000000000201' and currency='COP' and ticket_price_min=35000
 and latitude=6.23 and longitude=-75.57),
 'ranked event includes canonical display projection');
select set_config('request.jwt.claims','{"sub":"17180000-0000-4000-8000-000000009001","role":"authenticated"}',true);
select ok(exists(select 1 from public.mde_hybrid_search_listings('zzsan1718secret',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2,'SAN1718 Private')
 where id='17180000-0000-4000-8000-000000000103'),
 'owner can search same private listing under actual creator RLS');
reset role;

set local role anon;
select set_config('request.jwt.claims','{"role":"anon"}',true);
select lives_ok($$select count(*) from public.hybrid_search_listings('zzsan1718nomatch',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2)$$,
 'legacy anonymous rental RPC remains callable');
select throws_ok($$select * from public.mde_hybrid_search_listings('x',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2,'SAN1718 Laureles')$$,
 '42501','permission denied for function mde_hybrid_search_listings','anonymous direct rental projection denied');
select throws_ok($$select * from public.mde_hybrid_search_events('x',
 (array[1.0,0.0]::real[] || array_fill(0.0::real,array[766]))::vector,2)$$,
 '42501','permission denied for function mde_hybrid_search_events','anonymous direct event projection denied');
reset role;
select * from finish();
rollback;
