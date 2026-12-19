alter table stok_patokan rename to gudang_patokan;
alter table kiriman rename to gudang_kiriman;
alter table kiriman_item rename to gudang_kiriman_item;
alter function public.kiriman_masuk(uuid) rename to gudang_kiriman_masuk;
-- 11. Tandai pembelian masuk gudang (BEFORE INSERT)
create or replace function public.trg_pembelian_tandai_gudang() returns trigger
language plpgsql security definer set search_path to 'public' as $f$
begin
  if exists (select 1 from cabang where id=new.cabang_id and pakai_gudang)
     and exists (select 1 from bahan_baku b join gudang_barang g on g.kunci=b.gudang_kunci
                 where b.id=new.bahan_baku_id and g.dihitung) then
    new.ke_gudang := true;
  end if;
  return new;
end $f$;
drop trigger if exists trg_pembelian_tandai_gudang on pembelian;
create trigger trg_pembelian_tandai_gudang before insert on pembelian
  for each row execute function trg_pembelian_tandai_gudang();

-- helper: ubah stok gudang + catat mutasi
create or replace function public.gudang_ubah_stok(p_kunci text, p_jumlah numeric, p_jenis text, p_ref uuid, p_ket text)
returns numeric language plpgsql security definer set search_path to 'public' as $f$
declare v numeric;
begin
  update gudang_barang set stok = stok + p_jumlah, diubah = now() where kunci = p_kunci returning stok into v;
  if v is null then raise exception 'Barang gudang % tidak ada', p_kunci; end if;
  insert into gudang_mutasi(kunci,jenis,jumlah,stok_sesudah,ref_id,keterangan,oleh)
  values (p_kunci,p_jenis,p_jumlah,v,p_ref,p_ket,auth.uid());
  return v;
end $f$;
revoke all on function public.gudang_ubah_stok(text,numeric,text,uuid,text) from public, anon, authenticated;

-- 12. Trigger stok pembelian: bercabang ke gudang bila ke_gudang
create or replace function public.tambah_stok_dari_pembelian() returns trigger
language plpgsql security definer set search_path to 'public' as $f$
begin
  if new.ke_gudang then
    perform gudang_ubah_stok((select gudang_kunci from bahan_baku where id=new.bahan_baku_id),
      round(new.jumlah * faktor_konversi(new.bahan_baku_id), 2), 'beli', new.id, 'Beli Stok');
  else
    update bahan_baku_stok set stok = stok + round(new.jumlah * faktor_konversi(new.bahan_baku_id), 2)
    where bahan_baku_id=new.bahan_baku_id and cabang_id=new.cabang_id;
  end if;
  return new;
end $f$;

create or replace function public.sesuaikan_stok_edit_pembelian() returns trigger
language plpgsql security definer set search_path to 'public' as $f$
begin
  if new.jumlah <> old.jumlah or new.bahan_baku_id <> old.bahan_baku_id then
    if old.ke_gudang then
      perform gudang_ubah_stok((select gudang_kunci from bahan_baku where id=old.bahan_baku_id),
        -round(old.jumlah * faktor_konversi(old.bahan_baku_id), 2), 'beli_ubah', old.id, 'Edit Beli Stok (lama)');
    else
      update bahan_baku_stok set stok = stok - round(old.jumlah * faktor_konversi(old.bahan_baku_id), 2)
      where bahan_baku_id=old.bahan_baku_id and cabang_id=old.cabang_id;
    end if;
    if new.ke_gudang then
      perform gudang_ubah_stok((select gudang_kunci from bahan_baku where id=new.bahan_baku_id),
        round(new.jumlah * faktor_konversi(new.bahan_baku_id), 2), 'beli_ubah', new.id, 'Edit Beli Stok (baru)');
    else
      update bahan_baku_stok set stok = stok + round(new.jumlah * faktor_konversi(new.bahan_baku_id), 2)
      where bahan_baku_id=new.bahan_baku_id and cabang_id=new.cabang_id;
    end if;
  end if;
  return new;
end $f$;

create or replace function public.kurangi_stok_hapus_pembelian() returns trigger
language plpgsql security definer set search_path to 'public' as $f$
begin
  if old.ke_gudang then
    perform gudang_ubah_stok((select gudang_kunci from bahan_baku where id=old.bahan_baku_id),
      -round(old.jumlah * faktor_konversi(old.bahan_baku_id), 2), 'beli_hapus', old.id, 'Beli Stok dihapus');
  else
    update bahan_baku_stok set stok = stok - round(old.jumlah * faktor_konversi(old.bahan_baku_id), 2)
    where bahan_baku_id=old.bahan_baku_id and cabang_id=old.cabang_id;
  end if;
  return old;
end $f$;

-- 13. Kirim dari gudang (Owner/Admin; MeyAdmin atas chat Boss Leo / Boss Puspita)
-- p_item: [{"kunci":"teh_original","kemasan":4}, ...]  (jumlah dalam kemasan utuh)
create or replace function public.gudang_kirim(p_cabang uuid, p_item jsonb, p_catatan text default null, p_darurat boolean default false)
returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare v_id uuid; r record; v_bahan uuid; v_jml numeric; v_daftar jsonb := '[]'::jsonb;
begin
  if not public.is_admin_or_owner() then raise exception 'Khusus Owner/Admin'; end if;
  if not exists (select 1 from cabang where id=p_cabang and pakai_gudang) then
    raise exception 'Outlet ini belum memakai gudang'; end if;
  if p_item is null or jsonb_array_length(p_item)=0 then raise exception 'Daftar barang kosong'; end if;
  insert into gudang_kiriman(cabang_id,darurat,catatan,dibuat_oleh) values (p_cabang,coalesce(p_darurat,false),nullif(btrim(p_catatan),''),auth.uid())
  returning id into v_id;
  for r in select g.*, (x->>'kemasan')::numeric kemasan from jsonb_array_elements(p_item) x
           join gudang_barang g on g.kunci = x->>'kunci' loop
    if r.kemasan is null or r.kemasan <= 0 then raise exception 'Jumlah % harus lebih dari 0', r.nama; end if;
    v_jml := r.kemasan * r.kemasan_isi;
    if r.stok < v_jml then raise exception 'Stok gudang % tidak cukup (sisa % %)', r.nama,
      trim_scale(round(r.stok / r.kemasan_isi, 2)), r.kemasan_nama; end if;
    select id into v_bahan from bahan_baku where cabang_id=p_cabang and gudang_kunci=r.kunci limit 1;
    if v_bahan is null then raise exception 'Bahan % belum ada di outlet ini', r.nama; end if;
    insert into gudang_kiriman_item(kiriman_id,kunci,bahan_baku_id,jumlah_kirim) values (v_id,r.kunci,v_bahan,v_jml);
    perform gudang_ubah_stok(r.kunci, -v_jml, 'kirim', v_id, 'Kirim ke '||(select nama from cabang where id=p_cabang));
    v_daftar := v_daftar || jsonb_build_object('barang', r.nama, 'kemasan', r.kemasan, 'kemasan_nama', r.kemasan_nama);
  end loop;
  if jsonb_array_length(v_daftar) <> jsonb_array_length(p_item) then raise exception 'Ada kunci barang yang tidak dikenal'; end if;
  insert into log_aktivitas(cabang_id,user_id,aksi,keterangan) values (p_cabang,auth.uid(),'Kirim Stok',
    (select string_agg((e->>'barang')||' '||(e->>'kemasan')||' '||(e->>'kemasan_nama'), ', ') from jsonb_array_elements(v_daftar) e));
  return jsonb_build_object('kiriman_id', v_id, 'barang', v_daftar);
end $f$;

-- 14. Terima gudang_kiriman (kasir outlet itu atau Owner/Admin)
-- p_item: null = semua cocok; atau [{"kunci":"cup_22","kemasan_terima":9}, ...] untuk yang kurang
create or replace function public.gudang_terima(p_kiriman uuid, p_item jsonb default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare k gudang_kiriman%rowtype; r record; v_terima numeric; v_kurang jsonb := '[]'::jsonb; v_x jsonb;
begin
  select * into k from gudang_kiriman where id=p_kiriman for update;
  if not found then raise exception 'Kiriman tidak ada'; end if;
  if not (public.is_admin_or_owner() or public.user_di_cabang(k.cabang_id)) then raise exception 'Tidak punya akses ke outlet ini'; end if;
  if k.status <> 'dikirim' then raise exception 'Kiriman ini sudah %', k.status; end if;
  for r in select i.*, g.nama, g.kemasan_isi, g.kemasan_nama from gudang_kiriman_item i join gudang_barang g on g.kunci=i.kunci where i.kiriman_id=p_kiriman loop
    v_x := (select x from jsonb_array_elements(coalesce(p_item,'[]'::jsonb)) x where x->>'kunci'=r.kunci limit 1);
    v_terima := case when v_x is null then r.jumlah_kirim else (v_x->>'kemasan_terima')::numeric * r.kemasan_isi end;
    if v_terima < 0 or v_terima > r.jumlah_kirim then raise exception 'Jumlah terima % tidak boleh lebih dari yang dikirim', r.nama; end if;
    update gudang_kiriman_item set jumlah_terima=v_terima where id=r.id;
    update bahan_baku_stok set stok = stok + v_terima where bahan_baku_id=r.bahan_baku_id and cabang_id=k.cabang_id;
    if not found then insert into bahan_baku_stok(bahan_baku_id,cabang_id,stok) values (r.bahan_baku_id,k.cabang_id,v_terima); end if;
    if v_terima < r.jumlah_kirim then
      -- yang kurang dianggap masih di gudang; dicek lewat SO gudang
      perform gudang_ubah_stok(r.kunci, r.jumlah_kirim - v_terima, 'kurang_terima', p_kiriman, 'Kurang saat diterima outlet');
      v_kurang := v_kurang || jsonb_build_object('barang', r.nama,
        'kurang', trim_scale(round((r.jumlah_kirim - v_terima)/r.kemasan_isi,2)), 'kemasan_nama', r.kemasan_nama);
    end if;
  end loop;
  update gudang_kiriman set status='diterima', diterima_at=now(), diterima_oleh=auth.uid(), ada_kurang = jsonb_array_length(v_kurang)>0 where id=p_kiriman;
  insert into log_aktivitas(cabang_id,user_id,aksi,keterangan) values (k.cabang_id,auth.uid(),'Terima Kiriman',
    case when jsonb_array_length(v_kurang)=0 then 'lengkap' else 'kurang: '||(select string_agg((e->>'barang')||' '||(e->>'kurang')||' '||(e->>'kemasan_nama'),', ') from jsonb_array_elements(v_kurang) e) end);
  return jsonb_build_object('kiriman_id', p_kiriman, 'lengkap', jsonb_array_length(v_kurang)=0, 'kurang', v_kurang);
end $f$;

-- 15. Batalkan gudang_kiriman yang belum diterima (Owner/Admin)
create or replace function public.gudang_batal_kirim(p_kiriman uuid, p_alasan text)
returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare k gudang_kiriman%rowtype; r record;
begin
  if not public.is_admin_or_owner() then raise exception 'Khusus Owner/Admin'; end if;
  if nullif(btrim(p_alasan),'') is null then raise exception 'Alasan wajib diisi'; end if;
  select * into k from gudang_kiriman where id=p_kiriman for update;
  if not found then raise exception 'Kiriman tidak ada'; end if;
  if k.status <> 'dikirim' then raise exception 'Kiriman ini sudah %', k.status; end if;
  for r in select * from gudang_kiriman_item where kiriman_id=p_kiriman loop
    perform gudang_ubah_stok(r.kunci, r.jumlah_kirim, 'kirim_batal', p_kiriman, p_alasan);
  end loop;
  update gudang_kiriman set status='batal', catatan = coalesce(catatan||' | ','')||'Batal: '||p_alasan where id=p_kiriman;
  return jsonb_build_object('kiriman_id', p_kiriman, 'status', 'batal');
end $f$;

-- 16. Koreksi stok gudang (stok awal / SO gudang) — khusus Owner
create or replace function public.gudang_koreksi(p_kunci text, p_kemasan_baru numeric, p_alasan text, p_awal boolean default false)
returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare g gudang_barang%rowtype; v_baru numeric;
begin
  if not public.is_owner() then raise exception 'Khusus Owner'; end if;
  if nullif(btrim(p_alasan),'') is null then raise exception 'Alasan wajib diisi'; end if;
  if p_kemasan_baru is null or p_kemasan_baru < 0 then raise exception 'Jumlah tidak boleh minus'; end if;
  select * into g from gudang_barang where kunci=p_kunci for update;
  if not found then raise exception 'Barang gudang tidak ada'; end if;
  v_baru := p_kemasan_baru * g.kemasan_isi;
  perform gudang_ubah_stok(p_kunci, v_baru - g.stok, case when p_awal then 'awal' else 'koreksi' end, null, p_alasan);
  return jsonb_build_object('barang', g.nama, 'lama', trim_scale(round(g.stok/g.kemasan_isi,2)), 'baru', p_kemasan_baru, 'kemasan_nama', g.kemasan_nama);
end $f$;

-- 17. Ubah patokan (Owner)
create or replace function public.gudang_patokan_atur(p_cabang uuid, p_kunci text, p_kirim_jika_sisa numeric, p_jumlah_kirim_kemasan numeric, p_otomatis boolean default false)
returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare g gudang_barang%rowtype;
begin
  if not public.is_owner() then raise exception 'Khusus Owner'; end if;
  select * into g from gudang_barang where kunci=p_kunci;
  if not found then raise exception 'Barang gudang tidak ada'; end if;
  if p_kirim_jika_sisa < 0 or p_jumlah_kirim_kemasan <= 0 then raise exception 'Angka tidak valid'; end if;
  insert into gudang_patokan(cabang_id,kunci,kirim_jika_sisa,jumlah_kirim,otomatis,diubah)
  values (p_cabang,p_kunci,p_kirim_jika_sisa,p_jumlah_kirim_kemasan*g.kemasan_isi,coalesce(p_otomatis,false),now())
  on conflict (cabang_id,kunci) do update set kirim_jika_sisa=excluded.kirim_jika_sisa, jumlah_kirim=excluded.jumlah_kirim,
    otomatis=excluded.otomatis, diubah=now();
  return jsonb_build_object('barang', g.nama, 'kirim_jika_sisa', p_kirim_jika_sisa, 'satuan', g.satuan, 'jumlah_kirim', p_jumlah_kirim_kemasan, 'kemasan_nama', g.kemasan_nama);
end $f$;

-- 18. Hitung ulang patokan otomatis (bubuk): sisa cukup 5 hari, minimal 100, dibulatkan ke atas per 50
create or replace function public.gudang_patokan_hitung()
returns int language plpgsql security definer set search_path to 'public' as $f$
declare n int;
begin
  with pakai as (
    select t.cabang_id, b.gudang_kunci kunci, sum(ti.qty*r.jumlah)/14.0 per_hari
    from transaksi t join transaksi_item ti on ti.transaksi_id=t.id
    join resep r on r.produk_id=ti.produk_id and r.ukuran=ti.ukuran
    join bahan_baku b on b.id=r.bahan_baku_id
    where t.status='selesai' and t.masuk_at > now()-interval '14 days' and b.gudang_kunci is not null
    group by 1,2)
  update gudang_patokan p set kirim_jika_sisa = greatest(100, ceil(coalesce(k.per_hari,0)*5/50.0)*50), diubah=now()
  from (select p2.cabang_id, p2.kunci, pk.per_hari from gudang_patokan p2 left join pakai pk using (cabang_id,kunci) where p2.otomatis) k
  where p.otomatis and p.cabang_id=k.cabang_id and p.kunci=k.kunci;
  get diagnostics n = row_count;
  return n;
end $f$;
revoke all on function public.gudang_patokan_hitung() from public, anon, authenticated;

-- 19. Status gudang & kebutuhan kirim (baca; Owner/Admin)
create or replace function public.gudang_status()
returns jsonb language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not public.is_admin_or_owner() then raise exception 'Khusus Owner/Admin'; end if;
  return jsonb_build_object(
    'gudang', (select coalesce(jsonb_agg(jsonb_build_object('kunci',g.kunci,'barang',g.nama,
        'stok_kemasan', trim_scale(round(g.stok/g.kemasan_isi,2)), 'kemasan_nama', g.kemasan_nama,
        'stok', g.stok, 'satuan', g.satuan,
        'perlu_belanja', g.belanja_jika_sisa is not null and g.stok <= g.belanja_jika_sisa,
        'dihitung', g.dihitung) order by g.urutan, g.nama),'[]') from gudang_barang g),
    'perlu_kirim', (select coalesce(jsonb_agg(jsonb_build_object('cabang_id',c.id,'outlet',c.nama,'kunci',g.kunci,'barang',g.nama,
        'sisa', trim_scale(round(s.stok,2)), 'satuan', g.satuan, 'patokan', p.kirim_jika_sisa,
        'kirim_kemasan', trim_scale(round(p.jumlah_kirim/g.kemasan_isi,2)), 'kemasan_nama', g.kemasan_nama,
        'gudang_cukup', g.stok >= p.jumlah_kirim) order by c.nama, g.urutan, g.nama),'[]')
      from gudang_patokan p join cabang c on c.id=p.cabang_id and c.pakai_gudang and c.aktif
      join gudang_barang g on g.kunci=p.kunci and g.dihitung
      join bahan_baku b on b.cabang_id=c.id and b.gudang_kunci=g.kunci
      join bahan_baku_stok s on s.bahan_baku_id=b.id and s.cabang_id=c.id
      where s.stok <= p.kirim_jika_sisa
        and not exists (select 1 from gudang_kiriman k join gudang_kiriman_item i on i.kiriman_id=k.id
                        where k.cabang_id=c.id and k.status='dikirim' and i.kunci=g.kunci)),
    'menunggu_terima', (select coalesce(jsonb_agg(jsonb_build_object('kiriman_id',k.id,'outlet',c.nama,
        'dibuat', to_char(k.dibuat at time zone 'Asia/Jakarta','DD/MM HH24:MI'))),'[]')
      from gudang_kiriman k join cabang c on c.id=k.cabang_id where k.status='dikirim'));
end $f$;

-- 20. Kiriman yang menunggu diterima di outlet saya (kasir)
create or replace function public.gudang_kiriman_masuk(p_cabang uuid)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $f$
begin
  if not (public.is_admin_or_owner() or public.user_di_cabang(p_cabang)) then raise exception 'Tidak punya akses ke outlet ini'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('kiriman_id',k.id,'darurat',k.darurat,'catatan',k.catatan,
      'dibuat', to_char(k.dibuat at time zone 'Asia/Jakarta','DD/MM HH24:MI'),
      'barang', (select jsonb_agg(jsonb_build_object('kunci',i.kunci,'barang',g.nama,
          'kemasan', trim_scale(round(i.jumlah_kirim/g.kemasan_isi,2)),'kemasan_nama',g.kemasan_nama) order by g.urutan, g.nama)
        from gudang_kiriman_item i join gudang_barang g on g.kunci=i.kunci where i.kiriman_id=k.id)) order by k.dibuat),'[]')
    from gudang_kiriman k where k.cabang_id=p_cabang and k.status='dikirim');
end $f$;

-- 21. Hak panggil
revoke all on function public.gudang_kirim(uuid,jsonb,text,boolean) from public, anon;
revoke all on function public.gudang_terima(uuid,jsonb) from public, anon;
revoke all on function public.gudang_batal_kirim(uuid,text) from public, anon;
revoke all on function public.gudang_koreksi(text,numeric,text,boolean) from public, anon;
revoke all on function public.gudang_patokan_atur(uuid,text,numeric,numeric,boolean) from public, anon;
revoke all on function public.gudang_status() from public, anon;
revoke all on function public.gudang_kiriman_masuk(uuid) from public, anon;
grant execute on function public.gudang_kirim(uuid,jsonb,text,boolean), public.gudang_terima(uuid,jsonb),
  public.gudang_batal_kirim(uuid,text), public.gudang_koreksi(text,numeric,text,boolean),
  public.gudang_patokan_atur(uuid,text,numeric,numeric,boolean), public.gudang_status(), public.gudang_kiriman_masuk(uuid)
  to authenticated;

comment on table gudang_barang is 'GUDANG: daftar barang gudang (kemasan tetap) + stok gudang. Diubah hanya lewat fungsi gudang_*.';
comment on table gudang_patokan is 'GUDANG: patokan kirim per outlet per barang (satuan dasar).';
comment on table gudang_kiriman is 'GUDANG: kiriman gudang ke outlet (dikirim/diterima/batal).';
comment on table gudang_kiriman_item is 'GUDANG: isi kiriman (satuan dasar).';
comment on table gudang_mutasi is 'GUDANG: riwayat keluar-masuk stok gudang, tidak pernah dihapus.';
comment on column cabang.pakai_gudang is 'GUDANG: saklar outlet memakai gudang (Beli Stok masuk gudang, isi rombong lewat kiriman).';
comment on column bahan_baku.gudang_kunci is 'GUDANG: sambungan bahan outlet ke gudang_barang.kunci.';
comment on column pembelian.ke_gudang is 'GUDANG: pembelian ini masuk stok gudang (bukan stok outlet).';
