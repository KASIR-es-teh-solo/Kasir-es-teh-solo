-- 11 Des 2026 (perintah Boss Leo "gas"): Stempel
-- 1) Batas ambil stempel setelah transaksi: 3 menit -> 30 detik; transaksi gratis (Rp0) tidak dihitung sebagai "transaksi terakhir".
-- 2) Hadiah ditukar PELANGGAN SENDIRI di outlet (scan QR meja kasir + GPS + stempel >= 10), tanpa kode 4 angka & tanpa tombol kasir.
--    Stempel dikurangi 10 (sisa tetap), tercatat transaksi Rp0 1 Es Teh Original besar, kasir dapat notifikasi.
-- Tidak ada tabel/kolom/fungsi yang dihapus; fungsi lama dibuat tidak aktif (stempel_tukar) atau tidak membuat kode lagi.

create or replace function public.stempel_cek(p_token uuid, p_cabang uuid)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare p record; t record; v_jml int; v_ori uuid := stempel_produk_ori(p_cabang);
begin
  select * into p from stempel_pelanggan where token = p_token;
  if not found then return json_build_object('ada', false, 'alasan', 'belum_daftar'); end if;
  if p.diblokir then return json_build_object('ada', false, 'alasan', 'diblokir'); end if;
  if p.terakhir_klaim is not null and p.terakhir_klaim > now() - interval '15 minutes' then
    return json_build_object('ada', false, 'alasan', 'tunggu',
      'tunggu_detik', ceil(extract(epoch from (p.terakhir_klaim + interval '15 minutes' - now())))::int);
  end if;
  -- pesanan online (Shopee/Grab) dan transaksi gratis (hadiah, Rp0) tidak ikut program stempel
  select * into t from transaksi where cabang_id = p_cabang and status = 'selesai'
    and coalesce(metode_bayar,'tunai') <> 'online' and total > 0
    order by created_at desc limit 1;
  if not found or t.created_at < now() - interval '30 seconds' or t.total <= 0 then
    return json_build_object('ada', false, 'alasan', 'tidak_ada');
  end if;
  select coalesce(sum(qty),0) into v_jml from transaksi_item where transaksi_id = t.id and produk_id = v_ori and lower(coalesce(ukuran,'')) = 'besar';
  if v_jml < 1 then return json_build_object('ada', false, 'alasan', 'bukan_ori_besar'); end if;
  if exists (select 1 from stempel_klaim where transaksi_id = t.id and dibatalkan_at is null) then
    return json_build_object('ada', false, 'alasan', 'sudah_diambil');
  end if;
  return json_build_object('ada', true, 'transaksi_id', t.id, 'jumlah', v_jml,
    'jam', to_char(t.created_at at time zone 'Asia/Jakarta', 'HH24.MI'));
end $function$;

create or replace function public.stempel_klaim(p_token uuid, p_transaksi uuid, p_kode text, p_lat double precision, p_lng double precision, p_akurasi double precision default null)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare p record; t record; v_cek json; s record; c record; v_jarak float8;
begin
  select * into t from transaksi where id = p_transaksi;
  if not found then raise exception 'Pesanan tidak ditemukan.'; end if;
  select * into s from stempel_pengaturan where cabang_id = t.cabang_id;
  if not found or s.kode <> btrim(coalesce(p_kode,'')) then
    raise exception 'Scan QR di meja kasir dulu ya 📷';
  end if;
  if p_lat is null or p_lng is null then raise exception 'Izinkan lokasi dulu ya 📍'; end if;
  select latitude, longitude into c from cabang where id = t.cabang_id;
  if c.latitude is not null and c.longitude is not null then
    v_jarak := stempel_jarak_m(p_lat, p_lng, c.latitude::float8, c.longitude::float8);
    if v_jarak - least(coalesce(p_akurasi, 0), 50) > s.radius_m then
      raise exception 'Ambil stempel harus di outlet ya 📍 (jarakmu ± % m)', round(v_jarak);
    end if;
  end if;
  perform pg_advisory_xact_lock(hashtext('stempel_' || t.cabang_id::text));
  v_cek := stempel_cek(p_token, t.cabang_id);
  if not (v_cek->>'ada')::boolean then
    raise exception '%', case v_cek->>'alasan'
      when 'tunggu' then 'Tunggu ' || ceil((v_cek->>'tunggu_detik')::int / 60.0) || ' menit lagi ya.'
      when 'sudah_diambil' then 'Stempel pesanan ini sudah diambil.'
      when 'belum_daftar' then 'Daftar dulu ya.'
      when 'diblokir' then 'Akun stempel ini diblokir. Hubungi kasir.'
      else 'Waktu ambil stempel (30 detik setelah bayar) sudah lewat. Lain kali scan langsung setelah bayar ya.' end;
  end if;
  if (v_cek->>'transaksi_id')::uuid <> p_transaksi then
    raise exception 'Pesanan sudah berganti. Scan ulang ya.';
  end if;
  select * into p from stempel_pelanggan where token = p_token for update;
  insert into stempel_klaim(pelanggan_id, transaksi_id, cabang_id, jumlah, jarak_m)
    values (p.id, p_transaksi, t.cabang_id, (v_cek->>'jumlah')::int, round(v_jarak));
  update stempel_pelanggan set stempel = stempel + (v_cek->>'jumlah')::int, total_cup = total_cup + (v_cek->>'jumlah')::int,
    terakhir_klaim = now() where id = p.id;
  return (json_build_object('tambah', (v_cek->>'jumlah')::int)::jsonb || stempel_info(p.id)::jsonb)::json;
end $function$;

-- Kode hadiah 4 angka tidak dibuat lagi (hadiah ditukar pelanggan sendiri).
create or replace function public.stempel_siapkan_hadiah(p_pel uuid)
 returns void language plpgsql security definer set search_path to 'public'
as $function$
begin
  return;
end $function$;

create or replace function public.stempel_info(p_pel uuid)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare r record; v_tunggu int := 0;
begin
  select * into r from stempel_pelanggan where id = p_pel;
  if r.terakhir_klaim is not null and r.terakhir_klaim > now() - interval '15 minutes' then
    v_tunggu := ceil(extract(epoch from (r.terakhir_klaim + interval '15 minutes' - now())))::int;
  end if;
  return json_build_object('nama', r.nama, 'stempel', r.stempel, 'total_cup', r.total_cup,
    'bisa_tukar', r.stempel >= 10, 'hadiah_kode', null, 'hadiah_sampai', null,
    'tunggu_detik', v_tunggu, 'diblokir', r.diblokir);
end $function$;

-- Pencarian di kasir: tidak lagi membawa kode hadiah.
create or replace function public.stempel_cari(p_cari text default ''::text)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare v text := lower(btrim(coalesce(p_cari,''))); v_wa text := stempel_wa_normal(p_cari);
begin
  if not is_pegawai() then raise exception 'Tidak diizinkan'; end if;
  return coalesce((select json_agg(x) from (
    select p.id, p.nama, '…' || right(p.wa, 4) wa, p.stempel, p.total_cup, p.terakhir_klaim, p.diblokir,
           null::text kode
      from stempel_pelanggan p
     where v = '' or lower(p.nama) like '%' || v || '%' or (length(v_wa) >= 3 and p.wa like '%' || v_wa || '%')
     order by p.terakhir_klaim desc nulls last, p.created_at desc limit 30) x), '[]'::json);
end $function$;

-- Jalur lama (kasir menekan Gratis) dinonaktifkan.
create or replace function public.stempel_tukar(p_kode text, p_cabang uuid)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
begin
  raise exception 'Hadiah stempel sekarang ditukar pelanggan sendiri lewat kartu stempel di outlet.';
end $function$;

-- Notifikasi kasir: klaim scan + hadiah yang ditukar pelanggan sendiri.
create or replace function public.stempel_klaim_terbaru(p_cabang uuid, p_sejak timestamp with time zone)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
begin
  if not is_pegawai() then raise exception 'Tidak diizinkan'; end if;
  return coalesce((select json_agg(y order by y.created_at) from (
    select * from (
      select k.id, k.jumlah, k.jenis, k.created_at, k.dibatalkan_at, p.nama, p.stempel
        from stempel_klaim k join stempel_pelanggan p on p.id = k.pelanggan_id
       where k.cabang_id = p_cabang and k.created_at > p_sejak and k.jenis = 'scan'
      union all
      select h.id, 10, 'tukar'::text, h.dipakai_at, null::timestamptz, p.nama, p.stempel
        from stempel_hadiah h join stempel_pelanggan p on p.id = h.pelanggan_id
       where h.cabang_id = p_cabang and h.dipakai_at > p_sejak and h.kode = 'MANDIRI'
    ) z order by z.created_at desc limit 20) y), '[]'::json);
end $function$;

-- Tukar hadiah oleh pelanggan sendiri (scan QR meja kasir + GPS + stempel >= 10).
create or replace function public.stempel_tukar_mandiri(p_token uuid, p_kode text, p_lat double precision, p_lng double precision, p_akurasi double precision default null)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare s record; c record; r record; v_jarak float8; v_ori uuid; v_harga numeric; v_tx uuid; v_h uuid := gen_random_uuid();
begin
  select * into s from stempel_pengaturan where kode = btrim(coalesce(p_kode,''));
  if not found then raise exception 'Scan QR di meja kasir dulu ya 📷'; end if;
  if p_lat is null or p_lng is null then raise exception 'Izinkan lokasi dulu ya 📍'; end if;
  select latitude, longitude into c from cabang where id = s.cabang_id;
  if c.latitude is not null and c.longitude is not null then
    v_jarak := stempel_jarak_m(p_lat, p_lng, c.latitude::float8, c.longitude::float8);
    if v_jarak - least(coalesce(p_akurasi, 0), 50) > s.radius_m then
      raise exception 'Tukar hadiah harus di outlet ya 📍 (jarakmu ± % m)', round(v_jarak);
    end if;
  end if;
  select * into r from stempel_pelanggan where token = p_token for update;
  if not found then raise exception 'Daftar dulu ya.'; end if;
  if r.diblokir then raise exception 'Akun stempel ini diblokir. Hubungi kasir.'; end if;
  if r.stempel < 10 then raise exception 'Stempelmu belum 10 ya.'; end if;
  v_ori := stempel_produk_ori(s.cabang_id);
  if v_ori is null then raise exception 'Menu Es Teh Original besar tidak ada di outlet ini.'; end if;
  select harga_besar into v_harga from produk where id = v_ori;
  insert into transaksi(kasir_id, cabang_id, total, subtotal, diskon, metode_bayar, client_tx_id)
    values (null, s.cabang_id, 0, v_harga, v_harga, 'tunai', 'hadiah-stempel-' || v_h) returning id into v_tx;
  insert into transaksi_item(transaksi_id, produk_id, ukuran, harga_satuan, qty, subtotal) values (v_tx, v_ori, 'besar', v_harga, 1, v_harga);
  insert into stempel_hadiah(id, pelanggan_id, kode, berlaku_sampai, dipakai_at, dipakai_oleh, transaksi_id, cabang_id)
    values (v_h, r.id, 'MANDIRI', now(), now(), null, v_tx, s.cabang_id);
  update stempel_pelanggan set stempel = stempel - 10 where id = r.id returning * into r;
  insert into log_aktivitas(cabang_id, user_id, aksi, keterangan)
    values (s.cabang_id, null, 'Hadiah stempel ditukar', r.nama || ' menukar sendiri 1 Es Teh Original besar GRATIS (sisa ' || r.stempel || ' stempel)');
  return (json_build_object('ditukar', true)::jsonb || stempel_info(r.id)::jsonb)::json;
end $function$;

revoke all on function public.stempel_tukar_mandiri(uuid, text, double precision, double precision, double precision) from public;
grant execute on function public.stempel_tukar_mandiri(uuid, text, double precision, double precision, double precision) to anon, authenticated;
