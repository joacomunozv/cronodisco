-- Cachos (dudo chileno): esquema Supabase
-- Se ejecuta en el MISMO proyecto de Cronodisco: reutiliza is_admin(), is_host() y los usuarios ya aprobados.
-- Solo crea objetos "cacho_*"; no modifica nada de Cronodisco. Se puede ejecutar más de una vez.
-- El servidor tira los dados y valida las reglas: ningún navegador (ni el del anfitrión) recibe dados que no deba ver.

create table if not exists public.cacho_games (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  host_id uuid references auth.users(id) on delete set null,
  host_name text not null default '',
  status text not null default 'lobby' check (status in ('lobby','playing','finished','cancelled')),
  start_dice int not null default 5 check (start_dice between 3 and 5),
  allow_calzar boolean not null default true,
  allow_obligar boolean not null default true,
  init_total int not null default 0,
  round int not null default 0,
  phase text not null default 'bid' check (phase in ('oblige','bid','reveal')),
  mode text not null default 'normal' check (mode in ('normal','abierto','cerrado')),
  dir int not null default 1 check (dir in (1,-1)),
  turn int,
  bid_q int, bid_f int, bid_seat int,
  hist jsonb not null default '[]',
  result jsonb,
  next_starter int,
  winner text,
  rev bigint not null default 0,
  created_at timestamptz not null default now(),
  finished_at timestamptz
);

-- token = llave secreta de cada celular; roll = dados bajo el cacho. Tabla sin políticas: nadie la lee directo.
create table if not exists public.cacho_players (
  id bigint generated always as identity primary key,
  game_id uuid not null references public.cacho_games(id) on delete cascade,
  token uuid not null unique default gen_random_uuid(),
  seat int not null,
  name text not null,
  n int not null default 0,
  roll int[] not null default '{}',
  obliged boolean not null default false,
  released boolean not null default false,
  unique (game_id, seat)
);
create unique index if not exists cacho_players_name_idx on public.cacho_players(game_id, lower(name));

alter table public.cacho_games   enable row level security;
alter table public.cacho_players enable row level security;
revoke all on public.cacho_games, public.cacho_players from anon, authenticated;
grant select on public.cacho_games to authenticated;
drop policy if exists cacho_host_read on public.cacho_games;
create policy cacho_host_read on public.cacho_games for select to authenticated
  using (public.is_admin() or (host_id = auth.uid() and public.is_host()));

/* ---------- funciones internas ---------- */

-- Siguiente asiento con dados, en el sentido indicado
create or replace function public.cacho_next_seat(p_game uuid, p_seat int, p_dir int) returns int
language sql stable security definer set search_path = public as $$
  select seat from cacho_players where game_id = p_game and n > 0 and seat <> p_seat
  order by case when (seat - p_seat) * p_dir > 0 then 0 else 1 end, seat * p_dir limit 1;
$$;

-- ¿Es válido el canto? p_n = dados de quien canta
create or replace function public.cacho_bid_ok(p_mode text, pq int, pf int, q int, f int, p_n int, p_total int) returns boolean
language sql immutable as $$
  select case
    when q is null or f is null or q < 1 or q > p_total or f not between 1 and 6 then false
    when p_mode <> 'normal' then                      -- obligo: ases no son comodín
      case when pq is null then true
           when f = pf then q > pq
           else p_n = 1 and (q > pq or (q = pq and f > pf)) end
    when pq is null then f <> 1 or p_n = 1            -- no se sale con ases, salvo con un dado
    when pf = 1 and f = 1 then q > pq
    when pf = 1 then q >= 2 * pq + 1
    when f = 1 then q >= (pq + 1) / 2                 -- mitad hacia arriba
    else q > pq or (q = pq and f > pf) end;
$$;

create or replace function public.cacho_deal(p_game uuid, p_starter int) returns void
language plpgsql security definer set search_path = public as $$
declare g cacho_games; s cacho_players; tot int; alive int;
begin
  select * into g from cacho_games where id = p_game;
  select count(*), coalesce(sum(n), 0) into alive, tot from cacho_players where game_id = p_game and n > 0;
  if alive < 2 then
    update cacho_games set status = 'finished', finished_at = now(), turn = null, rev = rev + 1,
      winner = (select name from cacho_players where game_id = p_game and n > 0 limit 1) where id = p_game;
    return;
  end if;
  select * into s from cacho_players where game_id = p_game and seat = p_starter;
  if not found or s.n = 0 then
    select * into s from cacho_players where game_id = p_game and seat = cacho_next_seat(p_game, p_starter, g.dir);
  end if;
  update cacho_players p set roll = coalesce((select array_agg(1 + floor(random() * 6)::int) from generate_series(1, p.n)), '{}')
    where game_id = p_game;
  update cacho_games set round = round + 1, turn = s.seat, mode = 'normal', bid_q = null, bid_f = null, bid_seat = null,
    hist = '[]', result = null, next_starter = null, rev = rev + 1,
    phase = case when g.allow_obligar and s.n = 1 and not s.obliged and tot > 2 then 'oblige' else 'bid' end
    where id = p_game;
end $$;

-- Partida del anfitrión conectado (bloqueada para escritura)
create or replace function public.cacho_own(p_game uuid) returns public.cacho_games
language plpgsql security definer set search_path = public as $$
declare g cacho_games;
begin
  select * into g from cacho_games where id = p_game for update;
  if not found or not (is_admin() or (g.host_id = auth.uid() and is_host())) then
    raise exception 'Solo el anfitrión de la partida puede hacer eso';
  end if;
  return g;
end $$;

-- Sacar a un jugador: en sala se borra; en juego queda sin dados y se repite la ronda
create or replace function public.cacho_drop(p_game uuid, p_seat int) returns void
language plpgsql security definer set search_path = public as $$
declare g cacho_games;
begin
  select * into g from cacho_games where id = p_game;
  if g.status = 'lobby' then
    delete from cacho_players where game_id = p_game and seat = p_seat;
    update cacho_games set rev = rev + 1 where id = p_game;
  elsif g.status = 'playing' and exists (select 1 from cacho_players where game_id = p_game and seat = p_seat and n > 0) then
    update cacho_players set n = 0, roll = case when g.phase = 'reveal' then roll else '{}' end where game_id = p_game and seat = p_seat;
    if g.phase = 'reveal' and (select count(*) from cacho_players where game_id = p_game and n > 0) > 1 then
      update cacho_games set rev = rev + 1 where id = p_game;
    else
      perform cacho_deal(p_game, coalesce(g.next_starter, g.turn, p_seat));
    end if;
  end if;
end $$;

/* ---------- anfitrión ---------- */

create or replace function public.cacho_create(p_dice int, p_calzar boolean, p_obligar boolean) returns json
language plpgsql security definer set search_path = public as $$
declare a text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; c text; g cacho_games;
begin
  if not is_host() then raise exception 'Tu usuario no está aprobado como anfitrión'; end if;
  loop
    select string_agg(substr(a, 1 + floor(random() * length(a))::int, 1), '') into c from generate_series(1, 4);
    begin
      insert into cacho_games (code, host_id, host_name, start_dice, allow_calzar, allow_obligar)
      values (c, auth.uid(), coalesce((select name from profiles where user_id = auth.uid()), ''),
              greatest(3, least(5, coalesce(p_dice, 5))), coalesce(p_calzar, true), coalesce(p_obligar, true)) returning * into g;
      return json_build_object('id', g.id, 'code', g.code);
    exception when unique_violation then null; end;
  end loop;
end $$;

-- Empezar, o pedir revancha si ya terminó
create or replace function public.cacho_start(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare g cacho_games; c int; s int;
begin
  g := cacho_own(p_game);
  if g.status not in ('lobby','finished') then raise exception 'La partida ya comenzó o se cerró'; end if;
  select count(*) into c from cacho_players where game_id = p_game;
  if c < 2 then raise exception 'Se necesitan al menos 2 jugadores'; end if;
  update cacho_players set n = g.start_dice, obliged = false where game_id = p_game;
  update cacho_games set status = 'playing', winner = null, finished_at = null, round = 0, dir = 1, init_total = c * g.start_dice where id = p_game;
  select seat into s from cacho_players where game_id = p_game order by random() limit 1;
  perform cacho_deal(p_game, s);
end $$;

create or replace function public.cacho_kick(p_game uuid, p_seat int) returns void
language plpgsql security definer set search_path = public as $$
begin perform cacho_own(p_game); perform cacho_drop(p_game, p_seat); end $$;

-- Permite que alguien que cambió de celular o navegador vuelva a entrar con su mismo nombre
create or replace function public.cacho_release(p_game uuid, p_seat int) returns void
language plpgsql security definer set search_path = public as $$
begin perform cacho_own(p_game); update cacho_players set released = true where game_id = p_game and seat = p_seat; end $$;

create or replace function public.cacho_close(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform cacho_own(p_game);
  update cacho_games set status = 'cancelled', turn = null, finished_at = now(), rev = rev + 1 where id = p_game and status in ('lobby','playing');
end $$;

/* ---------- jugadores ---------- */

create or replace function public.cacho_join(p_code text, p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare g cacho_games; p cacho_players; c int;
begin
  select * into g from cacho_games where code = upper(trim(p_code)) for update;
  if not found then raise exception 'No existe una partida con ese código'; end if;
  p_name := left(regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g'), 18);
  if p_name = '' then raise exception 'Escribe tu nombre'; end if;
  select * into p from cacho_players where game_id = g.id and lower(name) = lower(p_name);
  if found then
    if not p.released then raise exception 'Ya hay un jugador con ese nombre. Si eres tú, pide al anfitrión que toque "Reconectar".'; end if;
    update cacho_players set token = gen_random_uuid(), released = false where id = p.id returning * into p;
  else
    if g.status <> 'lobby' then raise exception 'La partida ya comenzó o terminó'; end if;
    select count(*) into c from cacho_players where game_id = g.id;
    if c >= 10 then raise exception 'La partida está llena (máximo 10)'; end if;
    insert into cacho_players (game_id, seat, name)
      values (g.id, (select coalesce(max(seat), 0) + 1 from cacho_players where game_id = g.id), p_name) returning * into p;
  end if;
  update cacho_games set rev = rev + 1 where id = g.id;
  return json_build_object('code', g.code, 'token', p.token, 'name', p.name, 'seat', p.seat);
end $$;

create or replace function public.cacho_leave(p_token uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p cacho_players;
begin
  select * into p from cacho_players where token = p_token;
  if not found then return; end if;
  perform 1 from cacho_games where id = p.game_id for update;
  perform cacho_drop(p.game_id, p.seat);
end $$;

-- Jugada. kind: bid | dudo | calzo | obligar | next. p_rev evita jugar sobre una mesa que ya cambió.
create or replace function public.cacho_act(p_token uuid, p_kind text, p_rev bigint, p_q int default null, p_f int default null, p_dir int default null, p_mode text default null) returns void
language plpgsql security definer set search_path = public as $$
declare g cacho_games; p cacho_players; b cacho_players; gid uuid; tot int; cnt int; ok boolean; who int; delta int; after int;
begin
  select game_id into gid from cacho_players where token = p_token;
  if not found then raise exception 'Ya no estás en esta partida'; end if;
  select * into g from cacho_games where id = gid for update;
  select * into p from cacho_players where token = p_token;
  if g.status <> 'playing' then raise exception 'La partida no está en curso'; end if;
  if p_rev is distinct from g.rev then raise exception 'La mesa cambió, intenta de nuevo'; end if;

  if p_kind = 'next' then
    if g.phase <> 'reveal' then raise exception 'La ronda aún no termina'; end if;
    perform cacho_deal(gid, g.next_starter); return;
  end if;
  if g.turn is distinct from p.seat then raise exception 'No es tu turno'; end if;

  if p_kind = 'obligar' then
    if g.phase <> 'oblige' then raise exception 'Ahora no se puede obligar'; end if;
    if p_mode is null or p_mode not in ('normal','abierto','cerrado') then raise exception 'Modo no válido'; end if;
    update cacho_players set obliged = true where id = p.id;
    update cacho_games set mode = p_mode, phase = 'bid', rev = rev + 1 where id = gid; return;
  end if;
  if g.phase <> 'bid' then raise exception 'Ahora no se puede jugar'; end if;
  select sum(n) into tot from cacho_players where game_id = gid;

  if p_kind = 'bid' then
    if not cacho_bid_ok(g.mode, g.bid_q, g.bid_f, p_q, p_f, p.n, tot) then raise exception 'Ese canto no es válido'; end if;
    if g.bid_q is null and p_dir in (1, -1) then g.dir := p_dir; end if;      -- quien parte elige el sentido
    update cacho_games set bid_q = p_q, bid_f = p_f, bid_seat = p.seat, dir = g.dir, turn = cacho_next_seat(gid, p.seat, g.dir),
      hist = hist || jsonb_build_object('seat', p.seat, 'q', p_q, 'f', p_f), rev = rev + 1 where id = gid;
    return;
  end if;

  if p_kind not in ('dudo','calzo') then raise exception 'Jugada no válida'; end if;
  if g.bid_q is null then raise exception 'Aún no hay un canto'; end if;
  if p_kind = 'calzo' and not (g.allow_calzar and g.mode = 'normal' and (tot * 2 >= g.init_total or p.n = 1)) then
    raise exception 'Ahora no se puede calzar';
  end if;
  select count(*) into cnt from cacho_players x, unnest(x.roll) d
    where x.game_id = gid and x.n > 0 and (d = g.bid_f or (d = 1 and g.mode = 'normal'));
  if p_kind = 'dudo' then
    ok := cnt < g.bid_q;                                   -- la duda fue acertada
    who := case when ok then g.bid_seat else p.seat end; delta := -1;
  else
    ok := cnt = g.bid_q; who := p.seat;
    delta := case when not ok then -1 when p.n < g.start_dice then 1 else 0 end;
  end if;
  update cacho_players set n = n + delta where game_id = gid and seat = who returning n into after;
  update cacho_games set phase = 'reveal', turn = null, next_starter = who, rev = rev + 1,
    result = jsonb_build_object('kind', p_kind, 'by', p.seat, 'ok', ok, 'count', cnt, 'seat', who, 'delta', delta, 'out', after = 0) where id = gid;
  if (select count(*) from cacho_players where game_id = gid and n > 0) = 1 then
    update cacho_games set status = 'finished', finished_at = now(),
      winner = (select name from cacho_players where game_id = gid and n > 0) where id = gid;
  end if;
end $$;

-- La mesa (anfitrión) también puede pasar a la siguiente ronda
create or replace function public.cacho_host_next(p_game uuid, p_rev bigint) returns void
language plpgsql security definer set search_path = public as $$
declare g cacho_games;
begin
  g := cacho_own(p_game);
  if g.status = 'playing' and g.phase = 'reveal' and g.rev = p_rev then perform cacho_deal(p_game, g.next_starter); end if;
end $$;

-- Estado de la mesa. Sin llave: solo información pública. Con llave: además los dados que ese jugador puede ver.
create or replace function public.cacho_state(p_code text, p_token uuid default null) returns json
language plpgsql stable security definer set search_path = public as $$
declare g cacho_games; m cacho_players; shown boolean; tot int; sees boolean;
begin
  select * into g from cacho_games where code = upper(trim(p_code));
  if not found then return null; end if;
  if p_token is not null then select * into m from cacho_players where token = p_token and game_id = g.id; end if;
  shown := g.phase = 'reveal' and g.status in ('playing','finished') and g.result is not null;
  select coalesce(sum(n), 0) into tot from cacho_players where game_id = g.id;
  sees := g.status = 'playing' and g.phase = 'bid' and m.id is not null and m.n > 0;
  return json_build_object(
    'code', g.code, 'status', g.status, 'rev', g.rev, 'round', g.round, 'phase', g.phase, 'mode', g.mode, 'dir', g.dir, 'turn', g.turn,
    'start_dice', g.start_dice, 'calzar', g.allow_calzar, 'obligar', g.allow_obligar, 'total', tot, 'winner', g.winner,
    'bid', case when g.bid_q is not null then json_build_object('q', g.bid_q, 'f', g.bid_f, 'seat', g.bid_seat) end,
    'hist', g.hist, 'result', g.result, 'next_starter', g.next_starter,
    'players', coalesce((select json_agg(json_build_object('seat', p.seat, 'name', p.name, 'n', p.n,
        'dice', case when shown or (sees and g.mode = 'abierto' and p.seat <> m.seat and p.n > 0) then p.roll end) order by p.seat)
      from cacho_players p where p.game_id = g.id), '[]'::json),
    'me', case when m.id is not null then json_build_object('seat', m.seat, 'name', m.name, 'n', m.n,
        'dice', case when sees and (g.mode = 'normal' or (g.mode = 'cerrado' and m.n = 1)) then m.roll end,
        'can_calzar', sees and g.turn = m.seat and g.bid_q is not null and g.allow_calzar and g.mode = 'normal' and (tot * 2 >= g.init_total or m.n = 1)) end);
end $$;

/* ---------- permisos ---------- */
-- Supabase otorga EXECUTE a anon/authenticated por defecto: se quita todo y se entrega solo lo necesario.
do $$ declare f record; begin
  for f in select oid::regprocedure s from pg_proc where pronamespace = 'public'::regnamespace and proname like 'cacho\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.s);
  end loop;
end $$;
grant execute on function public.cacho_join(text, text), public.cacho_leave(uuid), public.cacho_state(text, uuid),
  public.cacho_act(uuid, text, bigint, int, int, int, text) to anon, authenticated;
grant execute on function public.cacho_create(int, boolean, boolean), public.cacho_start(uuid), public.cacho_kick(uuid, int),
  public.cacho_release(uuid, int), public.cacho_close(uuid), public.cacho_host_next(uuid, bigint) to authenticated;
