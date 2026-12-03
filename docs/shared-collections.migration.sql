-- Millie Shared Collections — DRAFT migration (NOT applied).
-- Target: shared Supabase project tyvqnxqlwghndtymjazm (also powers Cueo).
-- Review before applying. Owner-scoped RLS matches the other millie_* tables;
-- public read is via a SECURITY DEFINER RPC keyed on a random share token, so
-- there is NO broad "anyone can SELECT" policy and collections can't be enumerated.

-- 1) Collections --------------------------------------------------------------
create table if not exists public.millie_shared_collections (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name          text not null default '',
  symbol        text not null default 'glyph-circle',
  -- URL-safe random token (the only thing a recipient needs). Unguessable.
  share_token   text not null unique default encode(gen_random_bytes(16), 'base64'),
  is_public     boolean not null default false,  -- sharing is opt-in per collection
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  deleted       boolean not null default false
);

-- 2) Items --------------------------------------------------------------------
create table if not exists public.millie_shared_collection_items (
  id            uuid primary key default gen_random_uuid(),
  collection_id uuid not null references public.millie_shared_collections(id) on delete cascade,
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  url           text not null default '',
  title         text not null default '',
  favicon_url   text,
  sort_order    double precision not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  deleted       boolean not null default false
);
create index if not exists millie_shared_collection_items_collection_idx
  on public.millie_shared_collection_items (collection_id);

-- 3) RLS: owner-only, mirrors the existing millie_* tables ---------------------
alter table public.millie_shared_collections enable row level security;
alter table public.millie_shared_collection_items enable row level security;

create policy "own collections" on public.millie_shared_collections
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own collection items" on public.millie_shared_collection_items
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());
-- NB: no public SELECT policy. Recipients never query these tables directly.

-- 4) Public read via token (SECURITY DEFINER; bypasses RLS safely) -------------
-- Returns a public collection + its items for a valid token, or NULL. Only
-- is_public, non-deleted rows are ever exposed. Granted to anon + authenticated.
create or replace function public.get_shared_collection(p_token text)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select case when c.id is null then null else jsonb_build_object(
    'id', c.id,
    'name', c.name,
    'symbol', c.symbol,
    'updated_at', c.updated_at,
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
               'url', i.url, 'title', i.title,
               'favicon_url', i.favicon_url, 'sort_order', i.sort_order)
               order by i.sort_order, i.created_at)
      from public.millie_shared_collection_items i
      where i.collection_id = c.id and i.deleted = false
    ), '[]'::jsonb)
  ) end
  from public.millie_shared_collections c
  where c.share_token = p_token and c.is_public = true and c.deleted = false;
$$;

revoke all on function public.get_shared_collection(text) from public;
grant execute on function public.get_shared_collection(text) to anon, authenticated;

-- 5) Realtime (optional): let the Millie client observe its own rows.
--    (If the project streams millie_* over Realtime, add these to the publication.)
-- alter publication supabase_realtime add table public.millie_shared_collections;
-- alter publication supabase_realtime add table public.millie_shared_collection_items;
