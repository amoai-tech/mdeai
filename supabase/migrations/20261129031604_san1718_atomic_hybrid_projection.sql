-- SAN-1718: rank filtered rentals and return grounded projections atomically.
-- Keep legacy RPC signatures, weights, RLS and grants. The existing rental
-- RRF algorithm moves into one shared ranker; no second search engine.
-- Event projection reuses the existing stable event function in one statement.
-- Apply only in the canonical MDE business database, never OpenBot storage.
do $migration$
declare
  vector_schema text := (
    select n.nspname from pg_extension e
    join pg_namespace n on n.oid = e.extnamespace where e.extname = 'vector'
  );
begin
  if vector_schema is null then raise exception 'pgvector is required'; end if;
  execute format($ddl$
    create or replace function private.mde_rank_listings(
      query_text text, query_embedding %1$I.vector, match_count integer,
      fts_weight double precision, semantic_weight double precision,
      rrf_k integer, query_neighborhood text
    )
    returns table(id uuid, similarity double precision)
    language sql stable security invoker set search_path = ''
    as $function$
      with fts as (
        select a.id, row_number() over (
          order by ts_rank_cd(a.fts_content, websearch_to_tsquery('spanish', query_text)) desc, a.id
        ) as rank
        from public.apartments a
        where (query_neighborhood is null or a.neighborhood = query_neighborhood)
          and a.fts_content @@ websearch_to_tsquery('spanish', query_text)
      ), scoped_distances as materialized (
        -- Exact distances inside the RLS-visible neighborhood. Do not let a
        -- global approximate index shortlist discard eligible local matches.
        select le.listing_id as id,
          le.embedding operator(%1$I.<=>) query_embedding as distance
        from public.listing_embeddings le
        join public.apartments a on a.id = le.listing_id
        where query_neighborhood is not null and a.neighborhood = query_neighborhood
      ), sem_raw as (
        -- Keep the existing unfiltered vector-index path for legacy callers.
        (select le.listing_id as id,
          le.embedding operator(%1$I.<=>) query_embedding as distance
         from public.listing_embeddings le
         join public.apartments a on a.id = le.listing_id
         where query_neighborhood is null
         order by distance limit match_count * 3)
        union all
        (select d.id, d.distance from scoped_distances d
         order by d.distance, d.id limit match_count * 3)
      ), sem as (
        select s.id, row_number() over (order by s.distance, s.id) as rank
        from sem_raw s
      ), rrf as (
        select coalesce(fts.id, sem.id) as id,
          coalesce(fts_weight / (rrf_k + fts.rank), 0.0) +
          coalesce(semantic_weight / (rrf_k + sem.rank), 0.0) as score
        from fts full outer join sem using (id)
      )
      select rrf.id, rrf.score::double precision from rrf
      order by rrf.score desc, rrf.id limit match_count
    $function$;
    revoke execute on function private.mde_rank_listings(text, %1$I.vector, integer, double precision, double precision, integer, text) from public, anon, authenticated, service_role;
    grant execute on function private.mde_rank_listings(text, %1$I.vector, integer, double precision, double precision, integer, text) to anon, authenticated, service_role;

    -- Compatibility wrapper: original signature, defaults and columns.
    create or replace function public.hybrid_search_listings(
      query_text text, query_embedding %1$I.vector, match_count integer default 10,
      fts_weight double precision default 1.5, semantic_weight double precision default 1.0,
      rrf_k integer default 60
    )
    returns table(id uuid, title text, description text, neighborhood text, city text,
      price_monthly numeric, bedrooms integer, bathrooms numeric, rating numeric,
      images text[], amenities text[], pet_friendly boolean, furnished boolean,
      status text, similarity double precision)
    language sql stable security invoker set search_path = ''
    as $function$
      select a.id, a.title, a.description, a.neighborhood, a.city,
        a.price_monthly, a.bedrooms, a.bathrooms, a.rating, a.images,
        a.amenities, a.pet_friendly, a.furnished, a.status, ranked.similarity
      from private.mde_rank_listings(query_text, query_embedding, match_count,
        fts_weight, semantic_weight, rrf_k, null) ranked
      join public.apartments a on a.id = ranked.id
      order by ranked.similarity desc, ranked.id
    $function$;
    revoke execute on function public.hybrid_search_listings(text, %1$I.vector, integer, double precision, double precision, integer) from public;
    grant execute on function public.hybrid_search_listings(text, %1$I.vector, integer, double precision, double precision, integer) to anon, authenticated, service_role;

    create or replace function public.mde_hybrid_search_listings(
      query_text text, query_embedding %1$I.vector, match_count integer,
      query_neighborhood text
    )
    returns table(id uuid, title text, neighborhood text, price_monthly numeric,
      price_daily numeric, currency text, bedrooms integer, furnished boolean,
      latitude numeric, longitude numeric, source_url text, similarity double precision)
    language sql stable security invoker set search_path = ''
    as $function$
      select a.id, a.title, a.neighborhood, a.price_monthly, a.price_daily,
        a.currency, a.bedrooms, a.furnished, a.latitude, a.longitude,
        a.source_url, ranked.similarity
      from private.mde_rank_listings(query_text, query_embedding,
        least(greatest(coalesce(match_count, 8), 1), 50), 1.5, 1.0, 60,
        nullif(btrim(query_neighborhood), '')) ranked
      join public.apartments a on a.id = ranked.id
      order by ranked.similarity desc, ranked.id
    $function$;
    revoke execute on function public.mde_hybrid_search_listings(text, %1$I.vector, integer, text) from public, anon, authenticated, service_role;
    grant execute on function public.mde_hybrid_search_listings(text, %1$I.vector, integer, text) to authenticated;

    create or replace function public.mde_hybrid_search_events(
      query_text text, query_embedding %1$I.vector, match_count integer
    )
    returns table(id uuid, name text, city text, event_start_time timestamptz,
      ticket_price_min numeric, currency text, latitude numeric, longitude numeric,
      similarity double precision)
    language sql stable security invoker set search_path = ''
    as $function$
      select e.id, e.name, e.city, e.event_start_time, e.ticket_price_min,
        e.currency, e.latitude, e.longitude, ranked.similarity
      from public.hybrid_search_events(query_text, query_embedding,
        least(greatest(coalesce(match_count, 8), 1), 50)) ranked
      join public.events e on e.id = ranked.id
      order by ranked.similarity desc, ranked.id
    $function$;
    revoke execute on function public.mde_hybrid_search_events(text, %1$I.vector, integer) from public, anon, authenticated, service_role;
    grant execute on function public.mde_hybrid_search_events(text, %1$I.vector, integer) to authenticated;
  $ddl$, vector_schema);
end
$migration$;
