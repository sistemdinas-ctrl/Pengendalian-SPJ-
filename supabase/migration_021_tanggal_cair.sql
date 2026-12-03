-- Migrasi 021 — admin memilih tanggal pencairan (menentukan bulan realisasi).
-- Jalankan sekali di Supabase Dashboard > SQL Editor. Aman dijalankan ulang.
--
-- Catatan:
--   * Data lama TIDAK diubah. disbursements yang sudah ada tetap memakai dicairkan_at lamanya.
--   * p_dicairkan_at opsional; bila tidak dikirim, perilaku lama (now()) tetap dipakai.
--   * Tanggal yang dipilih disimpan apa adanya (timestamptz) dan menjadi dasar
--     grafik "Realisasi per Bulan" serta laporan cut-off.

drop function if exists public.cairkan_pengajuan(uuid, text);

create or replace function public.cairkan_pengajuan(
  p_pengajuan_id uuid,
  p_idempotency_key text,
  p_dicairkan_at timestamptz default null
)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_status text; v_total numeric; r record; v_count int := 0;
  v_tanggal timestamptz := coalesce(p_dicairkan_at, now());
begin
  if not public.is_admin() then
    raise exception 'Hanya admin yang dapat mencairkan';
  end if;

  select status, total_nominal into v_status, v_total
    from public.pengajuan where id = p_pengajuan_id for update;

  if not found then raise exception 'Pengajuan tidak ditemukan'; end if;

  -- idempotency: key yang sama untuk pengajuan ini -> kembalikan hasil lama (jangan dobel).
  -- Dicek sebelum guard status agar retry setelah SELESAI tetap sukses, bukan error.
  if exists (
    select 1 from public.disbursements
     where pengajuan_id = p_pengajuan_id
       and (idempotency_key = p_idempotency_key
            or left(idempotency_key, length(p_idempotency_key) + 1) = p_idempotency_key || ':')
  ) then
    select max(dicairkan_at) into v_tanggal
      from public.disbursements where pengajuan_id = p_pengajuan_id;
    return jsonb_build_object('ok', true, 'idempotent', true, 'total', v_total, 'dicairkan_at', v_tanggal);
  end if;

  if v_status <> 'SIAP_DICAIRKAN' then
    raise exception 'Hanya status SIAP_DICAIRKAN yang bisa dicairkan (saat ini: %)', v_status;
  end if;

  for r in select id, nominal from public.pengajuan_items where pengajuan_id = p_pengajuan_id loop
    insert into public.disbursements (pengajuan_id, pengajuan_item_id, nominal, idempotency_key, dicairkan_oleh, dicairkan_at)
    values (p_pengajuan_id, r.id, r.nominal, p_idempotency_key || ':' || r.id::text, auth.uid(), v_tanggal)
    on conflict (pengajuan_item_id) do nothing;
    get diagnostics v_count = row_count;
  end loop;

  -- Langsung SELESAI, tanpa mampir ke CAIR.
  update public.pengajuan set status = 'SELESAI' where id = p_pengajuan_id;

  insert into public.audit_logs (actor, action, entity, entity_id, metadata)
  values (auth.uid(), 'pencairan', 'pengajuan', p_pengajuan_id::text,
          jsonb_build_object('total', v_total, 'idempotency_key', p_idempotency_key, 'dicairkan_at', v_tanggal));

  return jsonb_build_object('ok', true, 'idempotent', false, 'total', v_total, 'dicairkan_at', v_tanggal);
end $$;

grant execute on function public.cairkan_pengajuan(uuid, text, timestamptz) to authenticated;
