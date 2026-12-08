-- Multa unica de 2% e juros simples de mora de 1% ao mes, por dias completos de 24h.
-- Aplicar depois de security-hardening-portfolio.sql e one-business-day-grace.sql.
-- Somente apos validar contrato e homologar; nao aplicar retroativamente sem base contratual.
begin;

alter table public.subscription_invoices
  add column if not exists pix_amount numeric(12,2) check (pix_amount >= 0),
  add column if not exists pix_generation_key uuid,
  add column if not exists pix_quote_at timestamptz,
  add column if not exists pix_validity_seconds integer check (pix_validity_seconds between 1800 and 86400),
  add column if not exists amount_paid numeric(12,2) not null default 0 check (amount_paid >= 0),
  add column if not exists principal_remaining numeric(12,2) check (principal_remaining >= 0),
  add column if not exists late_fee_paid numeric(12,2) not null default 0 check (late_fee_paid >= 0),
  add column if not exists interest_remaining numeric(12,2) not null default 0 check (interest_remaining >= 0),
  add column if not exists interest_checkpoint_days integer not null default 0 check (interest_checkpoint_days >= 0),
  add column if not exists pix_payment_history jsonb not null default '[]'::jsonb
    check (jsonb_typeof(pix_payment_history) = 'array');

-- Faturas antigas quitadas continuam com seu valor historico, sem juros retroativos.
update public.subscription_invoices
set amount_paid = amount, principal_remaining = 0
where status = 'PAID' and amount_paid = 0;

-- Os Pix antigos conservam seu valor contratado; a manutencao consulta/cancela
-- o pedido remoto antes de emitir outro. Nunca altera o valor de um Pix em aberto.
update public.subscription_invoices
set pix_amount = amount
where mercado_pago_order_id is not null and pix_amount is null;

-- Dias corridos completos desde o vencimento (nao desde o fim da tolerancia).
create or replace function public.subscription_late_days(
  due_time timestamptz, at_time timestamptz
) returns integer language sql immutable strict
set search_path = ''
as $$
  select greatest(0, floor(extract(epoch from (at_time - due_time)) / 86400)::integer)
$$;

-- 1% / 30 = 1/3000 por dia. Arredondar somente o total do periodo a centavos.
create or replace function public.subscription_late_interest(
  principal numeric, days_late integer
) returns numeric language sql immutable strict
set search_path = ''
as $$
  select round(principal * greatest(0, days_late) / 3000, 2)
$$;

-- A multa incide uma unica vez sobre o valor original, desde o primeiro dia completo.
create or replace function public.subscription_late_fee(
  original_amount numeric, days_late integer
) returns numeric language sql immutable strict
set search_path = ''
as $
  select case when days_late >= 1 then round(original_amount * 0.02, 2) else 0::numeric end
$;

create or replace function public.subscription_invoice_balance(
  target_invoice_id uuid, at_time timestamptz
) returns table(days_late integer, principal numeric, late_fee numeric, interest numeric, total numeric)
language sql stable
set search_path = ''
as $$
  select
    d.days,
    coalesce(i.principal_remaining, i.amount),
    greatest(0, public.subscription_late_fee(i.amount, d.days) - i.late_fee_paid),
    i.interest_remaining + public.subscription_late_interest(
      coalesce(i.principal_remaining, i.amount),
      greatest(0, d.days - i.interest_checkpoint_days)
    ),
    coalesce(i.principal_remaining, i.amount)
      + greatest(0, public.subscription_late_fee(i.amount, d.days) - i.late_fee_paid)
      + i.interest_remaining
      + public.subscription_late_interest(
        coalesce(i.principal_remaining, i.amount),
        greatest(0, d.days - i.interest_checkpoint_days)
      )
  from public.subscription_invoices i
  cross join lateral (
    select public.subscription_late_days(i.due_at, at_time) as days
  ) d
  where i.id = target_invoice_id and i.status = 'PENDING'
$$;

-- Chamado somente apos consultar a order autenticada no Mercado Pago.
-- O lock serializa webhook/reconciliacao. O historico torna a baixa idempotente,
-- inclusive quando um Pix antigo e pago com valor insuficiente para o dia.
create or replace function public.settle_subscription_pix(
  target_external_reference text,
  target_order_id text,
  target_payment_id text,
  target_paid_amount numeric,
  payment_time timestamptz
) returns public.app_subscription
language plpgsql
set search_path = ''
as $$
declare
  invoice_row public.subscription_invoices;
  subscription_row public.app_subscription;
  balance record;
  applied_fee numeric;
  new_fee numeric;
  applied_interest numeric;
  applied_principal numeric;
  new_principal numeric;
  new_interest numeric;
begin
  if nullif(target_order_id, '') is null or nullif(target_payment_id, '') is null
     or target_paid_amount is null or target_paid_amount <= 0
     or target_paid_amount <> round(target_paid_amount, 2)
     or payment_time is null or payment_time > clock_timestamp() + interval '5 minutes' then
    raise exception 'Dados de pagamento invalidos';
  end if;

  select * into invoice_row from public.subscription_invoices
  where external_reference = target_external_reference for update;
  if not found then raise exception 'Fatura nao encontrada'; end if;

  if exists (
    select 1 from jsonb_array_elements(invoice_row.pix_payment_history) p
    where p->>'order_id' = target_order_id
  ) or (invoice_row.status = 'PAID' and invoice_row.mercado_pago_order_id = target_order_id) then
    select * into subscription_row from public.app_subscription where id = 'main';
    return subscription_row;
  end if;

  if invoice_row.status <> 'PENDING' or invoice_row.mercado_pago_order_id is distinct from target_order_id then
    raise exception 'Order nao corresponde a fatura pendente; reconciliar antes de gerar nova cobranca';
  end if;

  if target_paid_amount <> coalesce(invoice_row.pix_amount, invoice_row.amount) then
    raise exception 'Valor pago diverge da order registrada; reconciliacao necessaria';
  end if;

  select * into strict balance from public.subscription_invoice_balance(invoice_row.id, payment_time);
  if target_paid_amount > balance.total then
    raise exception 'Pagamento acima do saldo; reconciliacao necessaria';
  end if;
  applied_fee := least(target_paid_amount, balance.late_fee);
  new_fee := balance.late_fee - applied_fee;
  applied_interest := least(target_paid_amount - applied_fee, balance.interest);
  applied_principal := least(target_paid_amount - applied_fee - applied_interest, balance.principal);
  new_interest := balance.interest - applied_interest;
  new_principal := balance.principal - applied_principal;

  update public.subscription_invoices
  set amount_paid = amount_paid + target_paid_amount,
      principal_remaining = new_principal,
      late_fee_paid = late_fee_paid + applied_fee,
      interest_remaining = new_interest,
      interest_checkpoint_days = greatest(interest_checkpoint_days, balance.days_late),
      pix_payment_history = pix_payment_history || jsonb_build_array(jsonb_build_object(
        'order_id', target_order_id, 'payment_id', target_payment_id,
        'paid_amount', target_paid_amount, 'paid_at', payment_time,
        'days_late', balance.days_late, 'late_fee_paid', applied_fee, 'interest_paid', applied_interest,
        'principal_paid', applied_principal
      )),
      updated_at = clock_timestamp()
  where id = invoice_row.id;

  if new_principal = 0 and new_interest = 0 and new_fee = 0 then
    -- Preserva a regra existente de proximo ciclo e desbloqueio.
    return public.mark_subscription_invoice_paid(
      target_external_reference, target_order_id, target_payment_id, payment_time
    );
  end if;

  -- Pix confirmado, mas insuficiente na data do pagamento. Credita o que
  -- foi recebido e permite gerar APENAS o saldo restante. Nao libera acesso.
  -- Os juros seguintes incidem somente sobre o principal ainda em aberto.
  update public.subscription_invoices
  set mercado_pago_order_id = null, mercado_pago_payment_id = null,
      pix_qr_code = null, pix_qr_code_base64 = null, pix_ticket_url = null,
      pix_expires_at = null, pix_amount = null, pix_generation_key = null,
      pix_quote_at = null, pix_validity_seconds = null
  where id = invoice_row.id;

  select * into subscription_row from public.app_subscription where id = 'main';
  return subscription_row;
end;
$$;

-- Nao permite cancelar a divida pelo fluxo de desativar/reativar.
-- Uma assinatura sem cobranca vencida ainda pode ser desativada normalmente.
create or replace function public.deactivate_app_subscription()
returns public.app_subscription language plpgsql security definer
set search_path = ''
as $$
declare
  subscription_row public.app_subscription;
  deactivation_time timestamptz := clock_timestamp();
begin
  select * into subscription_row from public.app_subscription where id = 'main' for update;

  if exists (select 1 from public.subscription_invoices where subscription_id = 'main' and status = 'PENDING')
     or (subscription_row.billing_enabled and subscription_row.current_period_ends_at <= deactivation_time) then
    raise exception 'Regularize a mensalidade, multa e juros antes de desativar a assinatura';
  end if;

  update public.app_subscription
  set status = 'INACTIVE', billing_enabled = false, deactivated_at = deactivation_time,
      blocked_at = deactivation_time, updated_at = deactivation_time
  where id = 'main' returning * into subscription_row;
  return subscription_row;
end;
$$;

revoke all on function public.subscription_late_days(timestamptz,timestamptz) from public, anon, authenticated;
revoke all on function public.subscription_late_fee(numeric,integer) from public, anon, authenticated;
revoke all on function public.subscription_late_interest(numeric,integer) from public, anon, authenticated;
revoke all on function public.subscription_invoice_balance(uuid,timestamptz) from public, anon, authenticated;
revoke all on function public.settle_subscription_pix(text,text,text,numeric,timestamptz) from public, anon, authenticated;
revoke all on function public.deactivate_app_subscription() from public, anon, authenticated;
grant execute on function public.subscription_late_days(timestamptz,timestamptz) to service_role;
grant execute on function public.subscription_late_fee(numeric,integer) to service_role;
grant execute on function public.subscription_late_interest(numeric,integer) to service_role;
grant execute on function public.subscription_invoice_balance(uuid,timestamptz) to service_role;
grant execute on function public.settle_subscription_pix(text,text,text,numeric,timestamptz) to service_role;
grant execute on function public.deactivate_app_subscription() to service_role;

commit;
