-- =============================================================================
-- Blue Dragons — Calculadora e Gestão de Vendas
-- Rode este arquivo inteiro no Supabase: Dashboard → SQL Editor → New query.
-- Pode ser executado de novo sem perder dados (idempotente).
-- =============================================================================

create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_net;
create extension if not exists pg_cron;
-- Chamadas síncronas à API do Discord (fórum de parceiros: o pg_net não faz PATCH).
do $$
begin
  create extension if not exists http with schema extensions;
exception when others then
  raise warning 'Extensão http indisponível (Database → Extensions → http): o fórum de parceiros não vai funcionar. %', sqlerrm;
end $$;

-- -----------------------------------------------------------------------------
-- Tabelas
-- -----------------------------------------------------------------------------

-- Usuários do Supabase Auth que podem acessar o painel administrativo.
create table if not exists public.admins (
  user_id uuid primary key references auth.users (id) on delete cascade,
  criado_em timestamptz not null default now()
);

create table if not exists public.produtos (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (length(trim(nome)) between 1 and 60),
  icone text not null default '📦',
  preco_com_parceria numeric(12, 2) not null default 0 check (preco_com_parceria >= 0),
  preco_sem_parceria numeric(12, 2) not null default 0 check (preco_sem_parceria >= 0),
  categoria text not null default 'Geral',
  -- Materiais de craft por unidade (aba "Base Valores e Craft" da planilha).
  craft_placa int not null default 0 check (craft_placa >= 0),
  craft_material int not null default 0 check (craft_material >= 0),
  material_nome text not null default 'Plástico',
  ordem int not null default 0,
  ativo boolean not null default true,
  criado_em timestamptz not null default now()
);

create table if not exists public.parcerias (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (length(trim(nome)) between 1 and 60),
  responsavel text,
  observacoes text,
  ativo boolean not null default true,
  criado_em timestamptz not null default now()
);

-- Vendedores e administradores. O login é feito com o Discord: a pessoa é
-- reconhecida pelo ID do Discord cadastrado aqui.
create table if not exists public.vendedores (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (length(trim(nome)) between 2 and 40),
  discord_id text not null check (discord_id ~ '^\d{17,20}$'),
  admin boolean not null default false,
  ativo boolean not null default true,
  criado_em timestamptz not null default now()
);

-- Migração da versão com PIN (o login agora é pelo Discord).
alter table public.vendedores add column if not exists admin boolean not null default false;
alter table public.vendedores drop column if exists pin_hash;
alter table public.vendedores drop column if exists tentativas_falhas;
alter table public.vendedores drop column if exists bloqueado_ate;
alter table public.vendedores alter column discord_id set not null;
create unique index if not exists vendedores_discord_id_idx on public.vendedores (discord_id);
-- Nome que a pessoa usa no servidor do Discord (preenchido pelo bot, ver "Nomes do Discord").
alter table public.vendedores add column if not exists nome_discord text;
alter table public.vendedores add column if not exists no_servidor boolean;
alter table public.vendedores add column if not exists nome_discord_em timestamptz;
-- IDs dos cargos que a pessoa tem no servidor (também preenchido pelo bot).
alter table public.vendedores add column if not exists cargos text[] not null default '{}';
-- Foto do Discord (do servidor, se tiver; senão a da conta). Usada no ranking.
alter table public.vendedores add column if not exists avatar text;

-- Imagem do produto na calculadora (caminho no site ou URL). Sem imagem, usa o ícone (emoji).
alter table public.produtos add column if not exists imagem text;
drop function if exists public.listar_vendedores();
drop function if exists public.entrar_vendedor(uuid, text);
drop function if exists public.sair_vendedor(text);
drop function if exists public.registrar_venda(text, jsonb, uuid, text, text);
drop function if exists public.registrar_venda(text, jsonb, uuid, text);
drop function if exists public.minha_semana(text);
drop function if exists public.salvar_vendedor(uuid, text, text, boolean, text);
drop function if exists public._vendedor_da_sessao(text);
drop table if exists public.vendedor_sessoes;

create table if not exists public.vendas (
  id uuid primary key default gen_random_uuid(),
  numero bigint generated always as identity,
  criado_em timestamptz not null default now(),
  vendedor_id uuid not null references public.vendedores (id) on delete restrict,
  vendedor_nome text not null,
  parceria_id uuid references public.parcerias (id) on delete set null,
  parceria_nome text,
  com_parceria boolean not null default false,
  cliente text,
  total numeric(12, 2) not null check (total >= 0),
  comissao numeric(12, 2) not null default 0,
  observacao text,
  cancelada boolean not null default false,
  cancelada_em timestamptz
);

create index if not exists vendas_criado_em_idx on public.vendas (criado_em);

-- Cancelamento exige justificativa (função cancelar_venda).
alter table public.vendas add column if not exists cancelada_motivo text;
alter table public.vendas add column if not exists cancelada_por text;
create index if not exists vendas_vendedor_idx on public.vendas (vendedor_id);
-- Venda cancelada não volta: é refeita na semana atual (refazer_venda), e as duas ficam ligadas.
alter table public.vendas add column if not exists refeita_como uuid references public.vendas (id) on delete set null;
alter table public.vendas add column if not exists refeita_como_numero bigint;
alter table public.vendas add column if not exists refeita_de_numero bigint;

create table if not exists public.venda_itens (
  id bigint generated always as identity primary key,
  venda_id uuid not null references public.vendas (id) on delete cascade,
  produto_id uuid references public.produtos (id) on delete set null,
  produto_nome text not null,
  icone text,
  quantidade int not null check (quantidade > 0),
  preco_unitario numeric(12, 2) not null,
  subtotal numeric(12, 2) not null,
  comissao numeric(12, 2) not null default 0,
  craft_placa int not null default 0,
  craft_material int not null default 0,
  material_nome text
);

create index if not exists venda_itens_venda_idx on public.venda_itens (venda_id);

-- Configuração única (linha id = 1): webhooks do Discord e opções gerais.
create table if not exists public.configuracoes (
  id int primary key default 1 check (id = 1),
  nome_organizacao text not null default 'Blue Dragons',
  moeda text not null default 'R$ ',
  webhook_vendas text,
  webhook_relatorios text,
  notificar_vendas boolean not null default true,
  relatorio_automatico boolean not null default true,
  -- Pagamento do vendedor: % sobre (quantidade × preço de parceria), como na aba PAGAMENTO.
  percentual_comissao numeric(5, 4) not null default 0.15 check (percentual_comissao between 0 and 1),
  atualizado_em timestamptz not null default now()
);

-- Servidor do Discord de onde vêm os nomes dos vendedores.
alter table public.configuracoes add column if not exists discord_servidor_id text
  check (discord_servidor_id is null or discord_servidor_id ~ '^\d{17,20}$');

insert into public.configuracoes (id, discord_servidor_id) values (1, '1549634672877633588') on conflict (id) do nothing;
update public.configuracoes set discord_servidor_id = '1549634672877633588' where id = 1 and discord_servidor_id is null;

-- Cargos do servidor que dão acesso ao painel administrativo.
alter table public.configuracoes add column if not exists cargos_admin text[] not null default '{}';

-- Permissões das ações de impacto, por cargo do servidor: {"encerrar_parceria": ["<id do cargo>", ...], ...}.
-- O líder (administrador manual) tem todas e é quem gerencia esta lista.
alter table public.configuracoes add column if not exists permissoes jsonb not null default '{}'
  check (jsonb_typeof(permissoes) = 'object');

-- Pedidos feitos ao Discord (pg_net responde de forma assíncrona).
create table if not exists public.discord_pedidos (
  request_id bigint primary key,
  vendedor_id uuid references public.vendedores (id) on delete cascade,
  tipo text not null default 'membro',
  criado_em timestamptz not null default now()
);
alter table public.discord_pedidos add column if not exists tipo text not null default 'membro';
alter table public.discord_pedidos alter column vendedor_id drop not null;

-- Cargos do servidor configurado (lista usada no painel para escolher quem é admin).
create table if not exists public.discord_cargos (
  id text primary key,
  nome text not null,
  cor int not null default 0,
  posicao int not null default 0,
  atualizado_em timestamptz not null default now()
);

-- DEV: administrador do site (Discord e opções gerais). Só é definido direto no banco
-- (SQL Editor do Supabase); o site não consegue ler nem alterar esta tabela:
--   insert into public.devs (discord_id) values ('<ID do Discord>');
create table if not exists public.devs (
  discord_id text primary key check (discord_id ~ '^\d{17,20}$'),
  criado_em timestamptz not null default now()
);
alter table public.devs enable row level security;
revoke all on public.devs from anon, authenticated;

-- Cadastro completo das parcerias.
-- produtos: o que a organização parceira vende (texto, com a grafia padronizada entre as parcerias).
-- A primeira versão guardava produtos do nosso catálogo (uuid[]); troca pelo formato novo.
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'parcerias' and column_name = 'produtos' and udt_name = '_uuid') then
    alter table public.parcerias drop column produtos;
  end if;
end $$;
alter table public.parcerias add column if not exists produtos text[] not null default '{}';
alter table public.parcerias add column if not exists localizacao text check (localizacao is null or length(localizacao) <= 200);
alter table public.parcerias add column if not exists img_localizacao text;  -- caminhos no Storage (bucket "parcerias")
alter table public.parcerias add column if not exists img_banner text;
alter table public.parcerias add column if not exists img_cores text;        -- cores da organização: carro / uniforme (opcional)
alter table public.parcerias add column if not exists feita_por_id uuid references public.vendedores (id) on delete set null;
alter table public.parcerias add column if not exists feita_por_nome text;
alter table public.parcerias add column if not exists encerrada_em timestamptz;
alter table public.parcerias add column if not exists encerrada_motivo text;
alter table public.parcerias add column if not exists encerrada_por text;

-- Histórico de cada parceria (criação, edições, encerramento, reativação).
create table if not exists public.parceria_historico (
  id bigint generated always as identity primary key,
  parceria_id uuid not null references public.parcerias (id) on delete cascade,
  tipo text not null check (tipo in ('criada', 'editada', 'encerrada', 'reativada')),
  descricao text,
  autor text,
  criado_em timestamptz not null default now()
);
create index if not exists parceria_historico_idx on public.parceria_historico (parceria_id, criado_em);

-- Parcerias cadastradas antes do histórico existir ganham o registro de criação (com a data original).
insert into public.parceria_historico (parceria_id, tipo, descricao, criado_em)
select p.id, 'criada', 'Parceria cadastrada.', p.criado_em from public.parcerias p
where not exists (select 1 from public.parceria_historico h where h.parceria_id = p.id);

-- Imagens das parcerias: abrem por link direto (para aparecerem no fórum do Discord), mas ninguém
-- consegue listar o bucket; só quem acessa o painel vê a lista e só quem edita parcerias envia.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('parcerias', 'parcerias', true, 5242880, array['image/png', 'image/jpeg', 'image/webp', 'image/gif'])
on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- Pagamentos das comissões semanais aos vendedores.
-- Pode haver mais de um por semana (ex.: uma venda entrou depois do pagamento
-- e a diferença foi paga em seguida).
create table if not exists public.pagamentos (
  id uuid primary key default gen_random_uuid(),
  vendedor_id uuid not null references public.vendedores (id) on delete restrict,
  vendedor_nome text not null,
  semana_inicio date not null check (extract(isodow from semana_inicio) = 1),
  valor numeric(12, 2) not null check (valor > 0),
  observacao text check (observacao is null or length(observacao) <= 300),
  pago_por_discord text,
  pago_por_nome text,
  pago_em timestamptz not null default now()
);
create index if not exists pagamentos_semana_idx on public.pagamentos (semana_inicio, vendedor_id);

-- Ações (Elites) e metas de P1 (página ⚔️ Ações e P1). Cada registro guarda o percentual de bonificação da Gestão e o
-- bônus (percentual × dinheiro ganho), pago a quem registrou junto com a comissão, no pagamento semanal.
-- Mudar o percentual não altera os registros antigos. Cancelar tira do relatório (com motivo).
alter table public.configuracoes add column if not exists percentual_bonus_acao numeric(5, 4) not null default 0
  check (percentual_bonus_acao between 0 and 1);
alter table public.configuracoes add column if not exists percentual_bonus_p1 numeric(5, 4) not null default 0
  check (percentual_bonus_p1 between 0 and 1);
-- Meta semanal de ações: cada pessoa só recebe a parte do bônus se a soma do dinheiro das ações de que participou
-- na semana atingir a meta (0 = sem meta).
alter table public.configuracoes add column if not exists meta_acao numeric(16, 0) not null default 0 check (meta_acao >= 0);
-- Meta semanal de P1 (dinheiro sujo): o P1 só recebe o bônus se a soma das entradas dele na semana atingir a meta (0 = sem meta).
alter table public.configuracoes add column if not exists meta_p1 numeric(16, 0) not null default 0 check (meta_p1 >= 0);
-- Canais do Discord (aba DEV) onde sai cada registro (vazio = não posta).
alter table public.configuracoes add column if not exists webhook_acoes text;
alter table public.configuracoes add column if not exists webhook_p1 text;

create table if not exists public.acoes (
  id uuid primary key default gen_random_uuid(),
  numero bigint generated always as identity,
  nome text not null check (length(nome) between 2 and 60),          -- nome da ação
  vitoria boolean not null,
  valor numeric(16, 2) not null default 0 check (valor >= 0),        -- dinheiro ganho
  observacao text check (observacao is null or length(observacao) <= 300),
  percentual numeric(5, 4) not null default 0,                       -- bonificação da Gestão, na hora do registro
  bonus numeric(16, 2) not null default 0,
  vendedor_id uuid references public.vendedores (id) on delete set null,
  vendedor_nome text not null,
  criado_em timestamptz not null default now(),
  cancelada boolean not null default false,
  cancelada_em timestamptz,
  cancelada_motivo text,
  cancelada_por text
);
create index if not exists acoes_data_idx on public.acoes (criado_em);
-- Participantes: [{id (Discord, opcional), nome}]. O bônus da ação é dividido igualmente entre eles e o responsável
-- (quem registrou), que sempre entra na divisão.
alter table public.acoes add column if not exists participantes jsonb not null default '[]'::jsonb;
-- Resultado: vitoria = true, vitória; empate = true, empate (com vitoria = false); os dois false, derrota.
alter table public.acoes add column if not exists empate boolean not null default false;
-- Responsável indicado (membro do Discord); nulo = quem registrou (registros antigos). Ele vai primeiro em participantes.
alter table public.acoes add column if not exists responsavel_discord_id text;
alter table public.acoes add column if not exists responsavel_nome text check (responsavel_nome is null or length(responsavel_nome) <= 60);

-- Itens usados na ação: [{nome, produto_id, quantidade, perdidos, custo (por unidade), craft: [{material, quantidade}]}]. Só o
-- que foi perdido conta no custo e no craft (o do produto na hora do fechamento). O custo só aparece no relatório (lucro ou
-- prejuízo); não entra no bônus.
alter table public.acoes add column if not exists itens jsonb not null default '[]'::jsonb;
alter table public.acoes add column if not exists custo numeric(16, 2) not null default 0 check (custo >= 0);

-- Agendamento das ações: toda ação nasce aqui (a que já aconteceu nasce e fecha na hora); ao fechar, vira um registro em public.acoes.
create table if not exists public.acoes_agendadas (
  id uuid primary key default gen_random_uuid(),
  numero bigint generated always as identity,
  nome text not null check (length(nome) between 2 and 60),
  status text not null default 'aberta' check (status in ('aberta', 'andamento', 'fechada', 'cancelada')),
  vagas int not null check (vagas between 1 and 100),
  agora boolean not null default false,                      -- agendada para "agora"
  inicio_em timestamptz not null default now(),
  itens jsonb not null default '[]'::jsonb,                  -- [{nome, produto_id, quantidade, custo, perde}]
  observacao text check (observacao is null or length(observacao) <= 300),
  vendedor_id uuid references public.vendedores (id) on delete set null, -- quem agendou
  vendedor_nome text not null,
  vendedor_discord_id text,
  responsavel_discord_id text,
  responsavel_nome text not null,
  criado_em timestamptz not null default now(),
  iniciada_em timestamptz,
  encerrada_em timestamptz,
  encerrada_por text,
  cancelada_motivo text,
  -- Mensagem no Discord: "versao" sobe a cada mudança; discord_versao é a última enviada.
  versao int not null default 1,
  discord_versao int,
  discord_canal_id text,
  discord_msg_id text,
  discord_erro text
);
create index if not exists acoes_agendadas_status_idx on public.acoes_agendadas (status, inicio_em);
-- Escalados, por ordem de chegada (o responsável vem primeiro).
create table if not exists public.acoes_escalados (
  id bigint generated always as identity primary key,
  agendamento_id uuid not null references public.acoes_agendadas (id) on delete cascade,
  discord_id text,
  nome text not null check (length(nome) between 1 and 60),
  responsavel boolean not null default false,
  criado_em timestamptz not null default now()
);
create unique index if not exists acoes_escalados_discord_idx on public.acoes_escalados (agendamento_id, discord_id) where discord_id is not null;
create unique index if not exists acoes_escalados_nome_idx on public.acoes_escalados (agendamento_id, lower(nome)) where discord_id is null;
-- Itens já informados, com o último custo (sugestões do agendamento).
create table if not exists public.acoes_itens (
  chave text primary key,
  nome text not null check (length(nome) between 1 and 60),
  custo numeric(16, 2) not null default 0 check (custo >= 0),
  atualizado_em timestamptz not null default now()
);
-- Em quais resultados o item é perdido (ex.: pendrive em todos; arma só na derrota).
alter table public.acoes_itens add column if not exists perde text[] not null default '{vitoria,empate,derrota}'
  check (perde <@ '{vitoria,empate,derrota}'::text[]);
alter table public.acoes add column if not exists agendamento_id uuid references public.acoes_agendadas (id) on delete set null;
create unique index if not exists acoes_agendamento_idx on public.acoes (agendamento_id) where agendamento_id is not null;
-- Registrada já fechada (aconteceu sem escalação agendada): inicio_em é quando aconteceu e vale como data do registro.
alter table public.acoes_agendadas add column if not exists ja_feita boolean not null default false;
-- Só pelas funções (a página lê por agendamentos_lista).
alter table public.acoes_agendadas enable row level security;
alter table public.acoes_escalados enable row level security;
alter table public.acoes_itens enable row level security;
revoke all on public.acoes_agendadas, public.acoes_escalados, public.acoes_itens from anon, authenticated;
-- Canal onde o bot posta as escalações e a chave pública do bot (confere a assinatura dos cliques nos botões).
alter table public.configuracoes add column if not exists discord_canal_escalacoes text
  check (discord_canal_escalacoes is null or discord_canal_escalacoes ~ '^\d{17,20}$');
alter table public.configuracoes add column if not exists discord_chave_publica text
  check (discord_chave_publica is null or discord_chave_publica ~ '^[0-9a-f]{64}$');

-- Pagamento semanal por pessoa: "chave" = id do cadastro (vendedores.id) ou, para participante de ação sem cadastro,
-- 'd:<id do Discord>' (ou 'n:<nome>' para nome digitado). Quem se cadastra depois passa a receber pelo cadastro.
alter table public.pagamentos alter column vendedor_id drop not null;
alter table public.pagamentos add column if not exists discord_id text;
alter table public.pagamentos add column if not exists chave text;
update public.pagamentos p set chave = p.vendedor_id::text,
  discord_id = coalesce(p.discord_id, (select v.discord_id from public.vendedores v where v.id = p.vendedor_id))
where p.chave is null;
create index if not exists pagamentos_chave_idx on public.pagamentos (semana_inicio, chave);

-- Partes do bônus de uma ação: o responsável + os participantes, sem repetir (pelo cadastro, pelo id do Discord ou
-- pelo nome), cada um com bônus ÷ quantidade.
create or replace function public._acao_partes(p_vendedor_id uuid, p_vendedor_nome text, p_participantes jsonb, p_bonus numeric)
returns table (chave text, vendedor_id uuid, discord_id text, nome text, parte numeric, responsavel boolean)
language sql stable
set search_path = public
as $$
  with r as (
    select vd.id as vid, vd.discord_id as did, coalesce(vd.nome_discord, vd.nome, p_vendedor_nome) as nome, 0::bigint as ord
    from (select 1) x left join public.vendedores vd on vd.id = p_vendedor_id
    union all
    select vd.id, coalesce(vd.discord_id, nullif(e->>'id', '')), coalesce(nullif(e->>'nome', ''), vd.nome_discord, vd.nome), o
    from jsonb_array_elements(case when jsonb_typeof(p_participantes) = 'array' then p_participantes else '[]'::jsonb end)
         with ordinality t(e, o)
    left join public.vendedores vd on nullif(e->>'id', '') is not null and vd.discord_id = e->>'id'
  ),
  k as (
    select distinct on (y.chave) y.* from (
      select coalesce(r.vid::text, 'd:' || r.did, 'n:' || lower(r.nome)) as chave, r.* from r where coalesce(r.nome, '') <> ''
    ) y order by y.chave, y.ord
  )
  select k.chave, k.vid, k.did, k.nome, round(coalesce(p_bonus, 0) / (select count(*) from k)), k.ord = 0 from k order by k.ord;
$$;

-- Partes de uma ação: o responsável (indicado, ou quem registrou nas antigas) e os participantes, sem repetir.
create or replace function public._acao_partes_de(a public.acoes)
returns table (chave text, vendedor_id uuid, discord_id text, nome text, parte numeric, responsavel boolean)
language sql stable
set search_path = public
as $$
  select p.chave, p.vendedor_id, p.discord_id, p.nome, p.parte,
         case when a.responsavel_nome is null then p.responsavel else p.n = 1 end
  from public._acao_partes(case when a.responsavel_nome is null then a.vendedor_id end,
                           case when a.responsavel_nome is null then a.vendedor_nome end,
                           a.participantes, a.bonus) with ordinality p(chave, vendedor_id, discord_id, nome, parte, responsavel, n)
  order by p.n;
$$;

create table if not exists public.metas_p1 (
  id uuid primary key default gen_random_uuid(),
  numero bigint generated always as identity,
  itens_pegos text check (itens_pegos is null or length(itens_pegos) <= 500),
  itens_perdidos text check (itens_perdidos is null or length(itens_perdidos) <= 500),
  valor numeric(16, 2) not null default 0 check (valor >= 0),        -- dinheiro sujo ganho
  observacao text check (observacao is null or length(observacao) <= 300),
  percentual numeric(5, 4) not null default 0,
  bonus numeric(16, 2) not null default 0,
  vendedor_id uuid references public.vendedores (id) on delete set null,
  vendedor_nome text not null,
  criado_em timestamptz not null default now(),
  cancelada boolean not null default false,
  cancelada_em timestamptz,
  cancelada_motivo text,
  cancelada_por text
);

-- Comissões, bônus e valores em reais inteiros, sem centavos (registros antigos com centavos são arredondados).
update public.acoes set valor = round(valor), bonus = round(bonus) where valor <> round(valor) or bonus <> round(bonus);
update public.metas_p1 set valor = round(valor), bonus = round(bonus) where valor <> round(valor) or bonus <> round(bonus);
create index if not exists metas_p1_data_idx on public.metas_p1 (criado_em);
-- O P1 da entrada (membro do Discord): o bônus vai para ele. Entradas antigas, sem P1, ficam com quem registrou.
alter table public.metas_p1 add column if not exists p1_discord_id text;
alter table public.metas_p1 add column if not exists p1_nome text check (p1_nome is null or length(p1_nome) <= 60);

-- Produtos da facção que o P1 pega para bater a meta (ex.: C4 4.000, Ticket Corrida 5.500), cadastrados na Gestão
-- (Bonificação semanal), e o limite semanal, em dinheiro, do que cada P1 pode pegar (0 = sem limite).
alter table public.configuracoes add column if not exists limite_itens_p1 numeric(16, 0) not null default 0 check (limite_itens_p1 >= 0);
create table if not exists public.p1_itens (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (nome = btrim(nome) and length(nome) between 2 and 60),
  preco numeric(16, 0) not null check (preco > 0),
  ativo boolean not null default true,
  ordem int not null default 0,
  criado_em timestamptz not null default now()
);
create unique index if not exists p1_itens_nome_idx on public.p1_itens (lower(nome));
-- Cada retirada guarda o nome e o preço dos itens: mudar o cadastro não altera as antigas.
create table if not exists public.p1_retiradas (
  id uuid primary key default gen_random_uuid(),
  numero bigint generated always as identity,
  p1_discord_id text,
  p1_nome text not null check (length(p1_nome) <= 60),
  itens jsonb not null,                                              -- [{id, nome, quantidade, preco}]
  valor numeric(16, 0) not null check (valor > 0),                   -- soma de quantidade × preço
  observacao text check (observacao is null or length(observacao) <= 300),
  vendedor_id uuid references public.vendedores (id) on delete set null,
  vendedor_nome text not null,
  criado_em timestamptz not null default now(),
  cancelada boolean not null default false,
  cancelada_em timestamptz,
  cancelada_motivo text,
  cancelada_por text
);
create index if not exists p1_retiradas_data_idx on public.p1_retiradas (criado_em);
-- O que o P1 usou e perdeu dos itens da facção na entrada: [{id, nome, preco, usados, perdidos}]. Os textos itens_pegos e
-- itens_perdidos são das entradas antigas.
alter table public.metas_p1 add column if not exists itens jsonb not null default '[]'::jsonb;
-- Bônus do P1 em dinheiro limpo: dinheiro sujo - lavagem de membro (percentual_lavagem) - custo dos itens usados e perdidos
-- (custo_itens), vezes o percentual do bônus. Pode ficar negativo na entrada: desconta das outras da mesma semana.
alter table public.metas_p1 add column if not exists percentual_lavagem numeric(5, 2) not null default 0;
alter table public.metas_p1 add column if not exists custo_itens numeric(16, 0) not null default 0;

-- Usuários: ID usado para receber o pagamento das comissões e última vez que viu as novidades.
alter table public.vendedores add column if not exists id_pagamento text check (id_pagamento is null or length(id_pagamento) <= 40);
alter table public.vendedores add column if not exists novidades_vistas_em timestamptz;

-- Perfis de acesso (Vendedor, Só calculadora, Só parcerias…). O líder cria e edita na aba Gestão.
-- permissoes: o que o perfil pode ver e fazer (ver _permissoes_validas).
-- cargos: cargos do Discord que dão este perfil automaticamente (além do perfil do cadastro).
create table if not exists public.perfis (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (length(btrim(nome)) between 2 and 40),
  permissoes text[] not null default '{}',
  cargos text[] not null default '{}',
  ordem int not null default 0,
  criado_em timestamptz not null default now()
);
create unique index if not exists perfis_nome_idx on public.perfis (lower(nome));
-- padrao: o perfil que vale para todo usuário cadastrado (só um).
alter table public.perfis add column if not exists padrao boolean not null default false;
create unique index if not exists perfis_padrao_idx on public.perfis ((true)) where padrao;
alter table public.vendedores add column if not exists perfil_id uuid references public.perfis (id) on delete set null;

-- Acesso por código (para quem não consegue entrar com o Discord, ex.: conta sem e-mail).
-- O gestor gera um código de uso único (vale 24 h) no cadastro do usuário; a pessoa digita o código
-- no login, o site cria uma sessão anônima do Supabase e ela fica ligada ao cadastro (acessos_codigo).
-- Só o hash do código fica gravado.
create table if not exists public.codigos_acesso (
  id uuid primary key default gen_random_uuid(),
  vendedor_id uuid not null references public.vendedores (id) on delete cascade,
  codigo_hash text not null unique,
  criado_por text,
  criado_em timestamptz not null default now(),
  expira_em timestamptz not null,
  usado_em timestamptz
);
create table if not exists public.acessos_codigo (
  user_id uuid primary key references auth.users (id) on delete cascade,
  vendedor_id uuid not null references public.vendedores (id) on delete cascade,
  criado_em timestamptz not null default now()
);
create index if not exists acessos_codigo_vendedor_idx on public.acessos_codigo (vendedor_id);
-- Tentativas erradas (limite contra chute de códigos).
create table if not exists public.codigo_tentativas (
  user_id uuid not null,
  criado_em timestamptz not null default now()
);
create index if not exists codigo_tentativas_idx on public.codigo_tentativas (user_id, criado_em);
alter table public.codigos_acesso enable row level security;
alter table public.acessos_codigo enable row level security;
alter table public.codigo_tentativas enable row level security;
revoke all on public.codigos_acesso, public.acessos_codigo, public.codigo_tentativas from anon, authenticated;

-- Logs de login: cada volta do Discord para o site (o que o Discord devolveu, o que o Supabase gravou,
-- o cadastro encontrado e o aparelho). Serve para investigar login que volta com outra conta. Fica 30 dias.
create table if not exists public.login_logs (
  id bigint generated always as identity primary key,
  criado_em timestamptz not null default now(),
  user_id uuid,
  discord_id text,
  discord_usuario text,
  discord_nome text,
  cadastro text,
  erro text,
  dados jsonb not null default '{}'::jsonb
);
create index if not exists login_logs_criado_idx on public.login_logs (criado_em desc);
alter table public.login_logs enable row level security;
revoke all on public.login_logs from anon, authenticated;

-- Novidades mostradas ao entrar no site (preços, produtos e parcerias).
create table if not exists public.novidades (
  id bigint generated always as identity primary key,
  tipo text not null check (tipo in ('preco', 'produto', 'parceria')),
  titulo text not null,
  descricao text,
  criado_em timestamptz not null default now()
);
create index if not exists novidades_criado_em_idx on public.novidades (criado_em);
-- publicada = false: aviso automático (produto/parceria) esperando quem fez a alteração decidir se notifica.
-- para_vendedor / para_cargo: só aquele usuário / só quem tem aquele cargo do Discord (os dois vazios = todos).
alter table public.novidades add column if not exists publicada boolean not null default true;
alter table public.novidades add column if not exists autor_uid uuid;
alter table public.novidades add column if not exists autor text;
alter table public.novidades add column if not exists ref text;
alter table public.novidades add column if not exists para_vendedor uuid references public.vendedores (id) on delete cascade;
alter table public.novidades add column if not exists para_cargo text;
alter table public.novidades drop constraint if exists novidades_tipo_check;
alter table public.novidades add constraint novidades_tipo_check
  check (tipo in ('preco', 'produto', 'parceria', 'pagamento', 'mensagem'));
create index if not exists novidades_pendentes_idx on public.novidades (autor_uid) where not publicada;

-- Discord: webhook só para os pagamentos, horário do relatório, endereço do site (imagens) e
-- categoria onde o bot mantém os fóruns de parceiros.
alter table public.configuracoes add column if not exists webhook_pagamentos text;
-- Canal da fila de lavagem (mensagens de cada lavagem, editadas a cada mudança).
alter table public.configuracoes add column if not exists webhook_lavagens text;
-- Máquinas de lavagem (gestão): quantas há e quanto cada uma lava por vez (vazio = sem limite).
-- Uma lavagem acima do máximo é dividida em lotes; cada lavagem em andamento ocupa até uma máquina por lote.
-- Lavagem para membro (Gestão → Organização): percentual descontado do valor bruto lavado. Nunca desconta menos que o custo
-- da lavagem (máquinas + secagem); 0 = só o custo. O que passar do custo fica para a organização.
alter table public.configuracoes add column if not exists percentual_membro numeric(5, 2) not null default 0
  check (percentual_membro between 0 and 100);
alter table public.configuracoes add column if not exists lavagem_maquinas int not null default 1 check (lavagem_maquinas between 1 and 50);
alter table public.configuracoes add column if not exists lavagem_max_maquina numeric(16, 2) check (lavagem_max_maquina is null or lavagem_max_maquina > 0);
-- Impressoras 3D da fabricação de mochilas (gestão): quantas há, quantas mochilas cada uma faz por vez e o tempo de cada
-- rodada (segundos). Um pedido acima do máximo é dividido em lotes; cada pedido em andamento ocupa até uma impressora por lote.
alter table public.configuracoes add column if not exists fabricacao_impressoras int not null default 1 check (fabricacao_impressoras between 1 and 50);
alter table public.configuracoes add column if not exists fabricacao_max_impressora int not null default 5 check (fabricacao_max_impressora between 1 and 10000);
alter table public.configuracoes add column if not exists fabricacao_segundos int not null default 5 check (fabricacao_segundos between 1 and 86400);
-- Produto fabricado nas impressoras (a mochila): os materiais de cada unidade são o craft do cadastro dele.
alter table public.configuracoes add column if not exists fabricacao_produto_id uuid references public.produtos (id) on delete set null;
update public.configuracoes set fabricacao_produto_id = (
    select id from public.produtos where lower(btrim(nome)) like 'mochila%' order by ativo desc, lower(btrim(nome)) = 'mochila' desc, ordem limit 1)
  where id = 1 and fabricacao_produto_id is null;
alter table public.configuracoes add column if not exists relatorio_dia int not null default 1 check (relatorio_dia between 1 and 7); -- 1 = segunda
alter table public.configuracoes add column if not exists relatorio_hora time not null default '09:00';
alter table public.configuracoes add column if not exists relatorio_ultima_semana date;
alter table public.configuracoes add column if not exists site_url text not null default 'https://lorddarkspy.github.io/BlueDragons-Calc/'
  check (site_url ~ '^https://');
-- Endereço do projeto Supabase (link público das imagens das parcerias no Discord).
alter table public.configuracoes add column if not exists supabase_url text not null default 'https://smvggtvarsinaqlflrqt.supabase.co'
  check (supabase_url ~ '^https://');
alter table public.configuracoes add column if not exists discord_categoria_parceiros text
  check (discord_categoria_parceiros is null or discord_categoria_parceiros ~ '^\d{17,20}$');

-- Fórum de parceiros: um fórum por produto vendido (arma, munição…) e um post por parceria.
create table if not exists public.discord_foruns (
  chave text primary key,          -- nome do produto normalizado (sem acento, minúsculo)
  nome text not null,
  canal_id text,
  atualizado_em timestamptz not null default now()
);
create table if not exists public.discord_posts (
  parceria_id uuid not null,
  chave text not null,
  thread_id text not null,
  nome text,
  hash text,
  atualizado_em timestamptz not null default now(),
  primary key (parceria_id, chave)
);
-- Emojis dos produtos no servidor: o bot cria um por produto com imagem (bd_<nome>) e apaga quando o
-- produto é excluído ou perde a imagem. Sem chave estrangeira: a linha precisa sobrar para apagar o emoji.
-- Só mexe nos emojis desta tabela; emojis criados à mão no servidor nunca são alterados.
create table if not exists public.discord_emojis (
  produto_id uuid primary key,
  emoji_id text not null,
  nome text not null,
  imagem text,
  atualizado_em timestamptz not null default now()
);
alter table public.discord_emojis enable row level security;
revoke all on public.discord_emojis from anon, authenticated;

-- Estado da sincronização (última leitura dos canais, último erro…).
create table if not exists public.discord_estado (
  chave text primary key,
  valor text,
  em timestamptz not null default now()
);

-- Produtos iniciais (tabela de preços do Mercado Oculto). Só entram se a tabela estiver vazia.
insert into public.produtos (nome, icone, categoria, preco_com_parceria, preco_sem_parceria, craft_placa, craft_material, material_nome, ordem)
select * from (values
  ('Pendrive Fajuto',      '💾', 'Pendrives',   3000,  3600, 14, 14, 'Plástico', 10),
  ('Pendrive Comum',       '💾', 'Pendrives',   4200,  4800, 20, 20, 'Plástico', 20),
  ('Pendrive Incomum',     '💚', 'Pendrives',   6600,  7200, 24, 24, 'Plástico', 30),
  ('Pendrive Raro',        '❤️', 'Pendrives',  14400, 17280, 28, 28, 'Plástico', 40),
  ('Pendrive Especial',    '🖤', 'Pendrives',  30000, 31200, 34, 34, 'Plástico', 50),
  ('Serra',                '🪚', 'Ferramentas', 4800,  5400, 10, 10, 'Metal',    60),
  ('Chave de Fenda',       '🪛', 'Ferramentas', 3000,  3500,  8,  8, 'Metal',    70),
  ('Silenciador de Sinal', '📡', 'Ferramentas',10000, 11500, 15, 20, 'Metal',    80),
  ('Algema',               '⛓️', 'Ferramentas', 3600,  4200, 30, 30, 'Metal',    90)
) as p (nome, icone, categoria, preco_com_parceria, preco_sem_parceria, craft_placa, craft_material, material_nome, ordem)
where not exists (select 1 from public.produtos);

-- Craft em lista: [{"material": "Ferro", "quantidade": 1}, ...] por unidade do produto.
alter table public.produtos add column if not exists craft jsonb not null default '[]'
  check (jsonb_typeof(craft) = 'array');
alter table public.venda_itens add column if not exists craft jsonb not null default '[]';  -- total usado na linha

-- Para que serve o produto (aparece ao passar o mouse ou clicar na imagem, na calculadora).
alter table public.produtos add column if not exists serve_para text check (serve_para is null or length(serve_para) <= 300);

-- Serviços (produtos da categoria "Serviços"): não têm preço (o craft é opcional). O cadastro guarda o valor bruto por
-- unidade e os percentuais; na venda, quantidade × bruto: a máquina desconta o percentual dela, a organização
-- desconta o dela do que sobrou e o restante é devolvido ao cliente. O valor da venda (e a base da comissão) é a parte da organização.
alter table public.produtos add column if not exists servico boolean not null default false;
alter table public.produtos add column if not exists taxa_maquina numeric(5, 2)
  check (taxa_maquina is null or (taxa_maquina >= 0 and taxa_maquina < 100));
alter table public.produtos add column if not exists taxa_organizacao numeric(5, 2)
  check (taxa_organizacao is null or (taxa_organizacao > 0 and taxa_organizacao <= 100));
-- Lavagem (conta atual dos serviços): os custos saem em duas etapas e o cliente paga uma taxa sobre o bruto.
--   lavagem (taxa_maquina) = % do bruto → sobra o dinheiro molhado;
--   secagem (taxa_secagem) = % do dinheiro molhado → sobra o dinheiro limpo;
--   cliente recebe bruto − taxa cobrada (taxa_pista ou taxa_parceria, % do bruto);
--   a organização fica com o dinheiro limpo − o do cliente. (taxa_organizacao é da conta antiga e não é mais usada.)
alter table public.produtos add column if not exists taxa_secagem numeric(5, 2)
  check (taxa_secagem is null or (taxa_secagem >= 0 and taxa_secagem < 100));
alter table public.produtos add column if not exists taxa_pista numeric(5, 2)
  check (taxa_pista is null or (taxa_pista > 0 and taxa_pista <= 100));
alter table public.produtos add column if not exists taxa_parceria numeric(5, 2)
  check (taxa_parceria is null or (taxa_parceria > 0 and taxa_parceria <= 100));
-- Tempo da lavagem: minutos a cada 10.000 do valor bruto (vazio = a calculadora não mostra o tempo).
alter table public.produtos add column if not exists minutos_por_10mil numeric(8, 2)
  check (minutos_por_10mil is null or minutos_por_10mil > 0);
-- Matéria-prima da lavagem (farm): Alvejante a cada 10.000 do valor bruto (vazio = não usa). Arredonda para cima.
alter table public.produtos add column if not exists alvejante_por_10mil numeric(10, 2)
  check (alvejante_por_10mil is null or alvejante_por_10mil > 0);

-- (Colunas antigas do material da lavagem: o material agora fica no craft, com "a cada"; migradas mais abaixo.)
alter table public.produtos add column if not exists alvejante_a_cada numeric(14, 2) not null default 10000
  check (alvejante_a_cada > 0);
alter table public.produtos add column if not exists alvejante_nome text not null default 'Alvejante'
  check (length(btrim(alvejante_nome)) between 1 and 40);
drop function if exists public._alvejante(numeric, numeric);
drop function if exists public._alvejante(numeric, numeric, numeric);

-- Craft: cada material é {"material", "quantidade", "a_cada"}: gasta "quantidade" a cada "a_cada" unidades do produto
-- (padrão 1 = por unidade; ex.: 1 Solvente a cada 10.000 de Dinheiro Sujo). A quantidade pode ser decimal (ex.: 0,27
-- Filamento por unidade = 27% de uma carga). Total de p_qtd unidades: por material, p_qtd ÷ a_cada × quantidade,
-- arredondado para cima: inteiro se a quantidade é inteira; com 2 casas se é decimal (soma cargas parciais).
-- Usado na venda, na fila (lavagem e impressoras) e na previsão.
create or replace function public._craft_total(p_craft jsonb, p_qtd numeric)
returns jsonb
language sql immutable
as $$
  select coalesce(jsonb_agg(jsonb_build_object('material', x.material, 'quantidade', trim_scale(x.q)) order by x.ord), '[]'::jsonb)
  from (
    select e->>'material' as material, ord,
           case when (e->>'quantidade')::numeric = trunc((e->>'quantidade')::numeric)
                then ceil(round(coalesce(p_qtd, 0) / greatest(coalesce((e->>'a_cada')::numeric, 1), 1) * (e->>'quantidade')::numeric, 6))
                else ceil(round(coalesce(p_qtd, 0) / greatest(coalesce((e->>'a_cada')::numeric, 1), 1) * (e->>'quantidade')::numeric * 100, 6)) / 100
           end as q
    from jsonb_array_elements(coalesce(p_craft, '[]'::jsonb)) with ordinality t (e, ord)
  ) x
  where x.q > 0;
$$;
-- Preço de parceria liberado para o produto? Se não, cobra o preço de pista mesmo numa venda de parceria.
alter table public.produtos add column if not exists permite_parceria boolean not null default true;
-- Vai para a fila de fabricação: não é vendido direto. Entra na fila pela calculadora (serviço → fila de lavagem;
-- os outros → fila das impressoras) e a venda é registrada ao concluir. Serviço sempre vai para a fila.
-- Não se vende produto de fila junto com os outros. Migração (uma vez só): serviços e o produto fabricado da Gestão.
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'produtos' and column_name = 'vai_fila') then
    alter table public.produtos add column vai_fila boolean not null default false;
    update public.produtos set vai_fila = true
     where servico or id = (select fabricacao_produto_id from public.configuracoes where id = 1);
  end if;
end $$;
-- Botões de quantidade na calculadora: cada valor N vira o par −N / +N (até 4 valores; vazio = sem botões, só digitar).
alter table public.produtos add column if not exists botoes_quantidade int[] not null default '{1,5,10}';
alter table public.produtos drop constraint if exists produtos_botoes_quantidade_check;
alter table public.produtos add constraint produtos_botoes_quantidade_check
  check (cardinality(botoes_quantidade) <= 4 and array_position(botoes_quantidade, null) is null
         and 0 < all (botoes_quantidade) and 1000000 >= all (botoes_quantidade));

-- (Antigo) valor bruto único do serviço: agora os preços pista/parceria do serviço são os valores brutos.
alter table public.produtos add column if not exists valor_bruto numeric(12, 2)
  check (valor_bruto is null or valor_bruto > 0);
-- O que foi cobrado em cada serviço vendido (o subtotal do item é a parte da organização).
alter table public.venda_itens add column if not exists valor_bruto numeric(12, 2);
alter table public.venda_itens add column if not exists taxa_maquina numeric(5, 2);
alter table public.venda_itens add column if not exists taxa_organizacao numeric(5, 2);
alter table public.venda_itens add column if not exists valor_maquina numeric(12, 2);
alter table public.venda_itens add column if not exists valor_cliente numeric(12, 2);

-- Quantidades de até 999.999.999 por item: os valores das vendas cabem até R$ 99 trilhões.
alter table public.vendas alter column total type numeric(16, 2), alter column comissao type numeric(16, 2);
alter table public.venda_itens
  alter column preco_unitario type numeric(16, 2), alter column subtotal type numeric(16, 2),
  alter column comissao type numeric(16, 2), alter column valor_bruto type numeric(16, 2),
  alter column valor_maquina type numeric(16, 2), alter column valor_cliente type numeric(16, 2);
alter table public.pagamentos alter column valor type numeric(16, 2);
-- Serviço vendido na conta da lavagem: secagem e a taxa cobrada do cliente (valor_maquina = custo da lavagem).
alter table public.venda_itens add column if not exists taxa_secagem numeric(5, 2);
alter table public.venda_itens add column if not exists valor_secagem numeric(16, 2);
alter table public.venda_itens add column if not exists taxa_cliente numeric(5, 2);
-- Venda para membro (só no serviço de lavagem): o membro paga o percentual da Gestão (configuracoes.percentual_membro),
-- no mínimo o custo (produtos.taxa_membro é antiga e não é usada), e o vendedor não ganha comissão. O bruto é o preço de pista.
alter table public.produtos add column if not exists taxa_membro numeric(5, 2) not null default 15
  check (taxa_membro >= 0 and taxa_membro <= 100);
alter table public.vendas add column if not exists membro boolean not null default false;

-- A categoria é de serviços? ("Serviços", "Servicos", "serviço"…)
create or replace function public._categoria_servico(p_categoria text)
returns boolean
language sql immutable
as $$
  select lower(translate(btrim(coalesce(p_categoria, '')), 'çÇ', 'cc')) in ('servico', 'servicos');
$$;

-- Conta antiga (máquina + organização sobre o que sobrou): substituída pela da lavagem.
drop function if exists public._valores_servico(numeric, numeric, numeric);
drop function if exists public._calculo_servico(numeric, numeric, numeric);

-- Conta do serviço (lavagem): bruto − lavagem (% do bruto) = dinheiro molhado; − secagem (% do molhado) = dinheiro limpo.
-- O cliente recebe bruto − taxa cobrada (% do bruto); a organização fica com o dinheiro limpo − o do cliente.
-- Os valores finais (lavagem, secagem, cliente e organização) são arredondados para reais inteiros, sem centavos.
-- Membro (p_membro): p_taxa_cliente é o percentual de membro da Gestão, mas o desconto nunca é menor que o custo
-- (lavagem + secagem): se for, o membro recebe todo o dinheiro limpo e a organização fica com zero.
drop function if exists public._calculo_servico(numeric, numeric, numeric, numeric);
create or replace function public._calculo_servico(p_bruto numeric, p_taxa_lavagem numeric, p_taxa_secagem numeric, p_taxa_cliente numeric,
                                                   p_membro boolean default false)
returns table (valor_maquina numeric, valor_secagem numeric, valor_organizacao numeric, valor_cliente numeric)
language sql immutable
as $$
  select l.v, s.v, round(p_bruto - l.v - s.v - c.v), c.v
  from (select round(p_bruto * coalesce(p_taxa_lavagem, 0) / 100) as v) l
  cross join lateral (select round((p_bruto - l.v) * coalesce(p_taxa_secagem, 0) / 100) as v) s
  cross join lateral (select case when coalesce(p_membro, false) then least(p_bruto - l.v - s.v, round(p_bruto - p_bruto * coalesce(p_taxa_cliente, 0) / 100))
                                  else round(p_bruto - p_bruto * coalesce(p_taxa_cliente, 0) / 100) end as v) c;
$$;

-- Custo da lavagem + secagem sobre o bruto, em %: o mínimo cobrado do membro.
create or replace function public._taxa_custo(p_bruto numeric, p_maquina numeric, p_secagem numeric)
returns numeric
language sql immutable
as $$ select case when coalesce(p_bruto, 0) > 0 then round((coalesce(p_maquina, 0) + coalesce(p_secagem, 0)) / p_bruto * 100, 2) else 0 end; $$;

drop function if exists public._pct(numeric);

-- Valores do serviço para um bruto, para os avisos: "Bruto R$ 100.000 · Organização R$ 20.500 · Cliente R$ 65.000".
drop function if exists public._taxas_servico(numeric, numeric);
create or replace function public._valores_servico(p_bruto numeric, p_lavagem numeric, p_secagem numeric, p_cliente numeric)
returns text
language plpgsql stable
as $$
declare
  s record;
begin
  select * into s from public._calculo_servico(p_bruto, p_lavagem, p_secagem, p_cliente);
  return 'Bruto ' || public._formatar_valor(p_bruto) || ' · Organização ' || public._formatar_valor(s.valor_organizacao)
      || ' · Cliente ' || public._formatar_valor(s.valor_cliente);
end;
$$;

-- Converte o formato antigo (placas + um material) e zera as colunas antigas (roda uma vez só).
update public.produtos p set
  craft = coalesce((
    select jsonb_agg(jsonb_build_object('material', m.material, 'quantidade', m.quantidade) order by m.ord)
    from (values (1, 'Placa', p.craft_placa), (2, coalesce(nullif(btrim(p.material_nome), ''), 'Material'), p.craft_material)) as m (ord, material, quantidade)
    where m.quantidade > 0), '[]'::jsonb),
  craft_placa = 0, craft_material = 0
where p.craft = '[]'::jsonb and (p.craft_placa > 0 or p.craft_material > 0);

-- Imagens próprias dos produtos iniciais (só preenche se ainda estiver vazio).
update public.produtos p set imagem = 'img/produtos/' || i.arquivo
from (values
  ('Pendrive Fajuto', 'pendrive-fajuto.svg'), ('Pendrive Comum', 'pendrive-comum.svg'),
  ('Pendrive Incomum', 'pendrive-incomum.svg'), ('Pendrive Raro', 'pendrive-raro.svg'),
  ('Pendrive Especial', 'pendrive-especial.svg'), ('Serra', 'serra.svg'),
  ('Chave de Fenda', 'chave-de-fenda.svg'), ('Silenciador de Sinal', 'silenciador-de-sinal.svg'),
  ('Algema', 'algema.svg')
) as i (nome, arquivo)
where p.nome = i.nome and p.imagem is null;

-- -----------------------------------------------------------------------------
-- Permissões e RLS
-- -----------------------------------------------------------------------------

-- ID do Discord do usuário logado. Vem de auth.identities, que é preenchida pelo
-- próprio Supabase no login (os metadados do usuário não são usados porque o
-- usuário consegue editá-los).
-- Sem Discord: a sessão anônima ligada a um cadastro por um código de acesso vale como o ID daquele cadastro.
create or replace function public._discord_id()
returns text
language sql stable security definer
set search_path = public
as $$
  select coalesce(
    (select provider_id from auth.identities
      where user_id = auth.uid() and provider = 'discord'
      limit 1),
    (select v.discord_id from public.acessos_codigo a
       join public.vendedores v on v.id = a.vendedor_id
      where a.user_id = auth.uid()));
$$;

-- Cadastro (ativo) do usuário logado, ou nulo se ele não estiver cadastrado.
create or replace function public._vendedor_atual()
returns public.vendedores
language sql stable security definer
set search_path = public
as $$
  select * from public.vendedores
  where ativo and discord_id = public._discord_id();
$$;

create or replace function public._e_dev()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (select 1 from public.devs where discord_id = public._discord_id());
$$;

-- Líder: administrador manual (marcado no cadastro), da tabela admins ou DEV. Tem todas as permissões.
create or replace function public._e_lider()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select public._e_dev()
      or exists (select 1 from public.admins where user_id = auth.uid())
      or exists (select 1 from public.vendedores v where v.ativo and v.admin and v.discord_id = public._discord_id());
$$;

-- Tudo o que um perfil pode liberar: páginas, abas do painel e ações.
create or replace function public._permissoes_validas()
returns text[]
language sql immutable
as $$ select array[
  'ver_ranking', 'ver_calculadora', 'registrar_venda', 'ver_painel',
  'ver_relatorio', 'ver_vendas', 'ver_usuarios', 'ver_parcerias', 'ver_produtos', 'ver_gestao',
  'editar_parcerias', 'encerrar_parceria', 'registrar_pagamento', 'cancelar_venda', 'gerenciar_vendedores', 'gerenciar_produtos', 'enviar_notificacoes',
  'aprovar_cadastros', 'ver_lavagens', 'agendar_lavagem', 'gerenciar_lavagens', 'agendar_mochila', 'gerenciar_mochilas',
  'registrar_acao', 'registrar_p1', 'gerenciar_registros'] $$;

-- Permissões do usuário logado: o líder tem todas; os outros, as do perfil padrão, as do perfil do cadastro
-- e as dos perfis ligados a cargos que a pessoa tem no Discord, somadas.
create or replace function public._minhas_permissoes()
returns text[]
language sql stable security definer
set search_path = public
as $$
  select case when public._e_lider() then public._permissoes_validas()
  else coalesce((
    select array_agg(distinct x)
    from public.vendedores v
    join public.perfis pf on pf.padrao or pf.id = v.perfil_id or pf.cargos && v.cargos
    cross join unnest(pf.permissoes) x
    where v.ativo and v.discord_id = public._discord_id()
  ), '{}') end;
$$;

create or replace function public.tem_permissao(p_permissao text)
returns boolean
language sql stable security definer
set search_path = public
as $$ select p_permissao = any (public._minhas_permissoes()); $$;

-- Acesso ao painel (admin.html).
create or replace function public.is_admin()
returns boolean
language sql stable security definer
set search_path = public
as $$ select public.tem_permissao('ver_painel'); $$;

-- Perfis: limpa o nome, aceita só permissões conhecidas e IDs de cargo válidos.
create or replace function public._perfil_antes()
returns trigger
language plpgsql security definer
set search_path = public
as $$
begin
  new.nome := regexp_replace(btrim(coalesce(new.nome, '')), '\s+', ' ', 'g');
  new.permissoes := coalesce(array(select distinct x from unnest(coalesce(new.permissoes, '{}')) x
                                   where x = any (public._permissoes_validas()) order by 1), '{}');
  new.cargos := coalesce(array(select distinct x from unnest(coalesce(new.cargos, '{}')) x where x ~ '^\d{17,20}$' order by 1), '{}');
  return new;
end;
$$;
drop trigger if exists perfil_antes on public.perfis;
create trigger perfil_antes before insert or update on public.perfis
  for each row execute function public._perfil_antes();

-- Migração (uma vez só): cria os perfis iniciais a partir do acesso por cargo e das permissões antigas.
do $$
declare
  c public.configuracoes;
  v_vendedor uuid;
  v_cargo text;
  v_perms text[];
  v_nome text;
begin
  if exists (select 1 from public.perfis) then return; end if;
  insert into public.perfis (nome, permissoes, ordem)
  values ('Vendedor', array['ver_ranking', 'ver_calculadora', 'registrar_venda'], 10) returning id into v_vendedor;
  insert into public.perfis (nome, permissoes, ordem) values ('Só calculadora (visualizar)', array['ver_calculadora'], 20);
  insert into public.perfis (nome, permissoes, ordem) values ('Só parcerias (visualizar)', array['ver_painel', 'ver_parcerias'], 30);
  select * into c from public.configuracoes where id = 1;
  for v_cargo in
    select distinct x from (
      select unnest(coalesce(c.cargos_admin, '{}')) as x
      union select jsonb_array_elements_text(e.value) from jsonb_each(coalesce(c.permissoes, '{}'::jsonb)) e
    ) s where x ~ '^\d{17,20}$'
  loop
    v_perms := array['ver_ranking', 'ver_calculadora', 'registrar_venda'];
    if v_cargo = any (coalesce(c.cargos_admin, '{}')) then
      v_perms := v_perms || array['ver_painel', 'ver_relatorio', 'ver_vendas', 'ver_usuarios', 'ver_parcerias', 'ver_produtos', 'editar_parcerias'];
    end if;
    v_perms := v_perms || coalesce(array(select e.key from jsonb_each(coalesce(c.permissoes, '{}'::jsonb)) e where e.value ? v_cargo), '{}');
    v_nome := btrim(coalesce((select nome from public.discord_cargos where id = v_cargo), ''));
    if length(v_nome) < 2 then v_nome := 'Cargo ' || coalesce(nullif(v_nome, ''), right(v_cargo, 6)); end if;
    v_nome := left(v_nome, 40);
    if exists (select 1 from public.perfis where lower(nome) = lower(v_nome)) then
      v_nome := left(v_nome, 32) || ' ' || right(v_cargo, 6);
    end if;
    insert into public.perfis (nome, permissoes, cargos, ordem) values (v_nome, v_perms, array[v_cargo], 100);
  end loop;
  update public.vendedores set perfil_id = v_vendedor where perfil_id is null;
end $$;

-- Perfil padrão: vale para todo usuário cadastrado (sem precisar de cargo nem de perfil no cadastro).
-- Começa só com a calculadora (ver e simular, sem registrar vendas). Não pode ser excluído.
do $$
begin
  if exists (select 1 from public.perfis where padrao) then return; end if;
  update public.perfis set padrao = true, ordem = 0
   where id = (select id from public.perfis where lower(nome) = lower('Só calculadora (visualizar)') limit 1);
  if not found then
    insert into public.perfis (nome, permissoes, ordem, padrao)
    values ('Visualizar calculadora (padrão)', array['ver_calculadora'], 0, true);
  end if;
end $$;

create or replace function public._perfil_padrao_protegido()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if tg_op = 'DELETE' then
    if old.padrao and auth.uid() is not null then
      raise exception 'O perfil padrão não pode ser excluído: ele vale para todos os usuários cadastrados. Tire as permissões dele se não quiser dar nada.';
    end if;
    return old;
  end if;
  if auth.uid() is not null then
    new.padrao := case when tg_op = 'INSERT' then false else old.padrao end;
  end if;
  return new;
end;
$$;
drop trigger if exists perfis_padrao_protegido on public.perfis;
create trigger perfis_padrao_protegido before insert or update or delete on public.perfis
  for each row execute function public._perfil_padrao_protegido();

-- Solicitações de cadastro: quem entra com o Discord sem cadastro pede o acesso, e quem tem a
-- permissão "aprovar_cadastros" (ou o líder) aprova escolhendo o perfil, ou recusa com um motivo.
-- Aprovada, a linha sai daqui (a pessoa passa a estar em vendedores). Recusada, fica com o motivo
-- até a pessoa pedir de novo.
-- Migração (uma vez só, quando a tabela ainda não existe): quem cadastrava usuários passa a aprovar cadastros.
do $$
begin
  if to_regclass('public.solicitacoes_cadastro') is null then
    update public.perfis set permissoes = permissoes || array['aprovar_cadastros']
     where 'gerenciar_vendedores' = any (permissoes) and not ('aprovar_cadastros' = any (permissoes));
  end if;
end $$;
create table if not exists public.solicitacoes_cadastro (
  id uuid primary key default gen_random_uuid(),
  discord_id text not null unique check (discord_id ~ '^\d{17,20}$'),
  nome text not null check (length(btrim(nome)) between 2 and 40),
  id_pagamento text check (id_pagamento is null or length(id_pagamento) <= 40),
  mensagem text check (mensagem is null or length(mensagem) <= 300),
  avatar text,
  status text not null default 'pendente' check (status in ('pendente', 'recusada')),
  motivo text,
  decidido_por text,
  decidido_em timestamptz,
  criado_em timestamptz not null default now()
);

-- Produtos: categoria e materiais do craft reaproveitam a grafia já usada (ignorando maiúsculas),
-- tiram espaços sobrando e juntam materiais repetidos.
create or replace function public._produto_antes()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  e jsonb;
  v_mat text;
  v_qtd numeric;
  v_padrao text;
  v_lista jsonb := '[]'::jsonb;
  v_idx int;
  v_cada int;
  v_custo numeric;
begin
  new.serve_para := nullif(btrim(coalesce(new.serve_para, '')), '');
  new.categoria := regexp_replace(btrim(coalesce(new.categoria, '')), '\s+', ' ', 'g');
  if new.categoria = '' then new.categoria := 'Geral'; end if;
  if length(new.categoria) > 30 then raise exception 'A categoria pode ter no máximo 30 caracteres.'; end if;
  select categoria into v_padrao from public.produtos where id <> new.id and lower(categoria) = lower(new.categoria) limit 1;
  new.categoria := coalesce(v_padrao, new.categoria);

  -- Serviço: os preços pista/parceria são os valores brutos por unidade; percentuais obrigatórios (craft opcional).
  -- Os outros produtos não guardam percentuais.
  new.servico := public._categoria_servico(new.categoria);
  if new.servico then new.vai_fila := true; end if;
  new.valor_bruto := null;
  -- Sem preço de parceria liberado: o preço de parceria fica zerado (cobra o de pista).
  if not new.permite_parceria then new.preco_com_parceria := 0; end if;
  if new.servico then
    if new.preco_sem_parceria <= 0 then raise exception 'Informe o preço bruto pista do serviço.'; end if;
    if new.permite_parceria and new.preco_com_parceria <= 0 then raise exception 'Informe o preço bruto parceria do serviço.'; end if;
    if new.taxa_maquina is null then raise exception 'Informe o percentual da lavagem.'; end if;
    new.taxa_secagem := coalesce(new.taxa_secagem, 0);
    if new.taxa_pista is null then raise exception 'Informe a taxa cobrada do cliente na pista.'; end if;
    if not new.permite_parceria then new.taxa_parceria := null;
    elsif new.taxa_parceria is null then raise exception 'Informe a taxa cobrada do cliente na parceria.'; end if;
    -- A taxa cobrada precisa cobrir a lavagem e a secagem (senão a organização sairia no prejuízo).
    v_custo := 100 - (100 - new.taxa_maquina) * (100 - new.taxa_secagem) / 100;
    if least(new.taxa_pista, coalesce(new.taxa_parceria, new.taxa_pista)) < v_custo then
      raise exception 'A taxa cobrada do cliente precisa ser de pelo menos % (o custo da lavagem + secagem).',
        replace(trim_scale(round(v_custo, 2))::text, '.', ',') || '%';
    end if;
  else
    new.taxa_maquina := null;
    new.taxa_organizacao := null;
    new.taxa_secagem := null;
    new.taxa_pista := null;
    new.taxa_parceria := null;
    new.minutos_por_10mil := null;
    new.alvejante_por_10mil := null;
  end if;

  if jsonb_typeof(coalesce(new.craft, '[]'::jsonb)) <> 'array' then raise exception 'Craft inválido.'; end if;
  for e in select * from jsonb_array_elements(coalesce(new.craft, '[]'::jsonb)) loop
    v_mat := regexp_replace(btrim(coalesce(e->>'material', '')), '\s+', ' ', 'g');
    continue when v_mat = '';
    if length(v_mat) > 30 then raise exception 'Nome de material muito longo (máximo 30 caracteres).'; end if;
    begin
      v_qtd := trim_scale(round((e->>'quantidade')::numeric, 4));
    exception when others then
      raise exception 'Quantidade inválida para o material %.', v_mat;
    end;
    if v_qtd is null or v_qtd <= 0 or v_qtd > 9999 then raise exception 'A quantidade de % deve ser maior que 0 e até 9999 (pode ter decimais, ex.: 0,27).', v_mat; end if;
    begin
      v_cada := coalesce(nullif(e->>'a_cada', '')::int, 1);
    exception when others then
      raise exception 'O "a cada" de % deve ser um número inteiro.', v_mat;
    end;
    if v_cada < 1 or v_cada > 1000000000 then raise exception 'O "a cada" de % deve ser de 1 a 1.000.000.000 unidades.', v_mat; end if;
    v_padrao := null;
    select m->>'material' into v_padrao
    from public.produtos p2, jsonb_array_elements(p2.craft) m
    where p2.id <> new.id and lower(m->>'material') = lower(v_mat) limit 1;
    v_mat := coalesce(v_padrao, v_mat);
    -- junta o mesmo material repetido (com o mesmo "a cada")
    v_idx := null;
    select (ord - 1)::int into v_idx from jsonb_array_elements(v_lista) with ordinality as x (m, ord)
    where lower(m->>'material') = lower(v_mat) and (m->>'a_cada')::int = v_cada;
    if v_idx is null then
      v_lista := v_lista || jsonb_build_array(jsonb_build_object('material', v_mat, 'quantidade', v_qtd, 'a_cada', v_cada));
    else
      v_lista := jsonb_set(v_lista, array[v_idx::text, 'quantidade'], to_jsonb(trim_scale((v_lista->v_idx->>'quantidade')::numeric + v_qtd)));
    end if;
  end loop;
  if jsonb_array_length(v_lista) > 15 then raise exception 'Use no máximo 15 materiais no craft.'; end if;
  new.craft := v_lista;
  return new;
end;
$$;
drop trigger if exists produto_antes on public.produtos;
create trigger produto_antes before insert or update on public.produtos
  for each row execute function public._produto_antes();

-- Migração: o material da lavagem dos campos antigos (quantidade a cada X em dinheiro) vira um material do craft,
-- com "a cada" em unidades do serviço (dinheiro ÷ preço bruto pista).
update public.produtos
   set craft = coalesce(craft, '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
         'material', alvejante_nome, 'quantidade', ceil(alvejante_por_10mil)::int,
         'a_cada', greatest(1, round(alvejante_a_cada / nullif(preco_sem_parceria, 0)))::int)),
       alvejante_por_10mil = null
 where alvejante_por_10mil > 0;

-- Serviços cadastrados com o valor bruto único: o bruto vira o preço pista e o de parceria (roda uma vez só).
update public.produtos set preco_sem_parceria = valor_bruto, preco_com_parceria = valor_bruto
where servico and valor_bruto is not null and preco_sem_parceria = 0;

-- Serviços da conta antiga (máquina + % da organização sobre o que sobrou) passam para a da lavagem com o mesmo
-- valor para o cliente: taxa cobrada = 100 − (100 − máquina) × (100 − organização) / 100, sem secagem (roda uma vez só).
update public.produtos set
  taxa_secagem = 0,
  taxa_pista = round(100 - (100 - taxa_maquina) * (100 - taxa_organizacao) / 100, 2),
  taxa_parceria = case when permite_parceria then round(100 - (100 - taxa_maquina) * (100 - taxa_organizacao) / 100, 2) end
where servico and taxa_pista is null and taxa_maquina is not null and taxa_organizacao is not null;

alter table public.admins enable row level security;
alter table public.produtos enable row level security;
alter table public.parcerias enable row level security;
alter table public.vendedores enable row level security;
alter table public.vendas enable row level security;
alter table public.venda_itens enable row level security;
alter table public.configuracoes enable row level security;

-- Recomeça as permissões do zero para os papéis usados pelo site.
revoke all on public.admins, public.produtos, public.parcerias, public.vendedores,
  public.vendas, public.venda_itens, public.configuracoes
  from anon, authenticated;

-- Produtos e parcerias: leitura pública dos ativos; admin gerencia tudo.
-- Visitantes só veem nome/status das parcerias (o resto do cadastro é interno).
grant select on public.produtos to anon, authenticated;
grant select (id, nome, ativo) on public.parcerias to anon;
grant select on public.parcerias to authenticated;
grant insert, update, delete on public.produtos to authenticated;
-- Ativar/encerrar só pelas funções encerrar_parceria / reativar_parceria (que exigem motivo e registram histórico).
grant insert (nome, responsavel, observacoes, produtos, localizacao, img_localizacao, img_banner, img_cores, feita_por_id, feita_por_nome),
  update (nome, responsavel, observacoes, produtos, localizacao, img_localizacao, img_banner, img_cores, feita_por_id, feita_por_nome)
  on public.parcerias to authenticated;
revoke delete on public.parcerias from authenticated;

alter table public.parceria_historico enable row level security;
revoke all on public.parceria_historico from anon, authenticated;
grant select on public.parceria_historico to authenticated;
drop policy if exists parceria_historico_admin on public.parceria_historico;
create policy parceria_historico_admin on public.parceria_historico for select to authenticated
  using (public.tem_permissao('ver_parcerias'));

drop policy if exists parcerias_imagens_ler on storage.objects;
create policy parcerias_imagens_ler on storage.objects for select to authenticated
  using (bucket_id = 'parcerias' and public.is_admin());
drop policy if exists parcerias_imagens_enviar on storage.objects;
create policy parcerias_imagens_enviar on storage.objects for insert to authenticated
  with check (bucket_id = 'parcerias' and public.tem_permissao('editar_parcerias'));
drop policy if exists parcerias_imagens_alterar on storage.objects;
create policy parcerias_imagens_alterar on storage.objects for update to authenticated
  using (bucket_id = 'parcerias' and public.tem_permissao('editar_parcerias'))
  with check (bucket_id = 'parcerias' and public.tem_permissao('editar_parcerias'));
drop policy if exists parcerias_imagens_apagar on storage.objects;
create policy parcerias_imagens_apagar on storage.objects for delete to authenticated
  using (bucket_id = 'parcerias' and public.tem_permissao('editar_parcerias'));

-- Perfis: quem acessa o painel lê (para o cadastro de usuários); só o líder cria, altera e apaga.
alter table public.perfis enable row level security;
revoke all on public.perfis from anon, authenticated;
grant select, insert, update, delete on public.perfis to authenticated;
drop policy if exists perfis_leitura on public.perfis;
create policy perfis_leitura on public.perfis for select to authenticated using (public.is_admin());
drop policy if exists perfis_lider on public.perfis;
create policy perfis_lider on public.perfis for all to authenticated
  using (public._e_lider()) with check (public._e_lider());

-- Novidades, fóruns e estado do Discord: só pelas funções.
alter table public.novidades enable row level security;
revoke all on public.novidades from anon, authenticated;
alter table public.discord_foruns enable row level security;
revoke all on public.discord_foruns from anon, authenticated;
alter table public.discord_posts enable row level security;
revoke all on public.discord_posts from anon, authenticated;
alter table public.discord_estado enable row level security;
revoke all on public.discord_estado from anon, authenticated;

drop policy if exists produtos_leitura on public.produtos;
create policy produtos_leitura on public.produtos for select
  using (ativo or public.is_admin());
drop policy if exists produtos_admin on public.produtos;
create policy produtos_admin on public.produtos for all to authenticated
  using (public.tem_permissao('gerenciar_produtos')) with check (public.tem_permissao('gerenciar_produtos'));

drop policy if exists parcerias_leitura on public.parcerias;
create policy parcerias_leitura on public.parcerias for select
  using (ativo or public.is_admin());
drop policy if exists parcerias_admin on public.parcerias;
drop policy if exists parcerias_editar on public.parcerias;
create policy parcerias_editar on public.parcerias for insert to authenticated
  with check (public.tem_permissao('editar_parcerias'));
drop policy if exists parcerias_alterar on public.parcerias;
create policy parcerias_alterar on public.parcerias for update to authenticated
  using (public.tem_permissao('editar_parcerias')) with check (public.tem_permissao('editar_parcerias'));

-- Usuários: só quem acessa o painel lê. Criação/edição via RPC salvar_vendedor.
grant select (id, nome, discord_id, admin, ativo, criado_em, nome_discord, no_servidor, nome_discord_em, cargos, avatar, id_pagamento, perfil_id) on public.vendedores to authenticated;
alter table public.discord_pedidos enable row level security;
revoke all on public.discord_pedidos from anon, authenticated;
alter table public.discord_cargos enable row level security;
revoke all on public.discord_cargos from anon, authenticated;
grant select on public.discord_cargos to authenticated;
drop policy if exists discord_cargos_admin on public.discord_cargos;
create policy discord_cargos_admin on public.discord_cargos for select to authenticated
  using (public.is_admin());
drop policy if exists vendedores_admin on public.vendedores;
create policy vendedores_admin on public.vendedores for select to authenticated
  using (public.is_admin());

-- Solicitações de cadastro: só quem aprova lê. Pedido, aprovação e recusa só pelas funções.
alter table public.solicitacoes_cadastro enable row level security;
revoke all on public.solicitacoes_cadastro from anon, authenticated;
grant select on public.solicitacoes_cadastro to authenticated;
drop policy if exists solicitacoes_aprovar on public.solicitacoes_cadastro;
create policy solicitacoes_aprovar on public.solicitacoes_cadastro for select to authenticated
  using (public.tem_permissao('aprovar_cadastros'));

-- Vendas: só o admin lê. Registro pela função registrar_venda; cancelamento só pela
-- função cancelar_venda (exige justificativa e a permissão "cancelar_venda").
grant select on public.vendas, public.venda_itens to authenticated;
drop policy if exists vendas_admin_leitura on public.vendas;
create policy vendas_admin_leitura on public.vendas for select to authenticated
  using (public.tem_permissao('ver_vendas'));
drop policy if exists vendas_admin_update on public.vendas;
drop policy if exists venda_itens_admin on public.venda_itens;
create policy venda_itens_admin on public.venda_itens for select to authenticated
  using (public.tem_permissao('ver_vendas'));

-- Pagamentos: quem vê o relatório lê. Registro somente pela função registrar_pagamento.
alter table public.pagamentos enable row level security;
revoke all on public.pagamentos from anon, authenticated;
grant select on public.pagamentos to authenticated;
drop policy if exists pagamentos_admin on public.pagamentos;
create policy pagamentos_admin on public.pagamentos for select to authenticated
  using (public.tem_permissao('ver_relatorio'));

-- Ações e metas de P1: cada aba só para quem tem a permissão dela (ex.: perfil ligado ao cargo P1 do Discord);
-- o relatório lê pelas funções. Gravação só pelas funções.
alter table public.acoes enable row level security;
alter table public.metas_p1 enable row level security;
revoke all on public.acoes, public.metas_p1 from anon, authenticated;
grant select on public.acoes, public.metas_p1 to authenticated;
drop policy if exists acoes_leitura on public.acoes;
create policy acoes_leitura on public.acoes for select to authenticated
  using (public.tem_permissao('registrar_acao'));
drop policy if exists metas_p1_leitura on public.metas_p1;
create policy metas_p1_leitura on public.metas_p1 for select to authenticated
  using (public.tem_permissao('registrar_p1'));

-- Produtos da facção: lê quem usa a aba Metas de P1 ou vê a Gestão; só o líder altera. Retiradas: gravação só pelas funções.
alter table public.p1_itens enable row level security;
alter table public.p1_retiradas enable row level security;
revoke all on public.p1_itens, public.p1_retiradas from anon, authenticated;
grant select, insert, update, delete on public.p1_itens to authenticated;
grant select on public.p1_retiradas to authenticated;
drop policy if exists p1_itens_leitura on public.p1_itens;
create policy p1_itens_leitura on public.p1_itens for select to authenticated
  using (public.tem_permissao('registrar_p1') or public.tem_permissao('ver_gestao'));
drop policy if exists p1_itens_lider on public.p1_itens;
create policy p1_itens_lider on public.p1_itens for all to authenticated
  using (public._e_lider()) with check (public._e_lider());
drop policy if exists p1_retiradas_leitura on public.p1_retiradas;
create policy p1_retiradas_leitura on public.p1_retiradas for select to authenticated
  using (public.tem_permissao('registrar_p1'));

-- Configurações: os admins leem; só o líder altera (Discord, cargos de acesso e permissões).
grant select, update on public.configuracoes to authenticated;
drop policy if exists configuracoes_admin on public.configuracoes;
create policy configuracoes_admin on public.configuracoes for select to authenticated
  using (public.is_admin());
drop policy if exists configuracoes_lider on public.configuracoes;
create policy configuracoes_lider on public.configuracoes for update to authenticated
  using (public._e_lider()) with check (public._e_lider());

create or replace function public._configuracoes_antes()
returns trigger
language plpgsql security definer
set search_path = public
as $$
begin
  -- Pelo site (usuário logado): fora a gestão (permissões, cargos de acesso, nome, moeda, comissão e agendamento do relatório), tudo é do DEV. (Jobs do banco não têm usuário.)
  if auth.uid() is not null and not public._e_dev()
     and (to_jsonb(new) - array['permissoes', 'cargos_admin', 'nome_organizacao', 'moeda', 'percentual_comissao', 'relatorio_automatico', 'relatorio_dia', 'relatorio_hora', 'lavagem_maquinas', 'lavagem_max_maquina', 'fabricacao_impressoras', 'fabricacao_max_impressora', 'fabricacao_segundos', 'fabricacao_produto_id', 'percentual_bonus_acao', 'percentual_bonus_p1', 'meta_p1', 'limite_itens_p1', 'meta_acao', 'percentual_membro', 'atualizado_em'])
       is distinct from (to_jsonb(old) - array['permissoes', 'cargos_admin', 'nome_organizacao', 'moeda', 'percentual_comissao', 'relatorio_automatico', 'relatorio_dia', 'relatorio_hora', 'lavagem_maquinas', 'lavagem_max_maquina', 'fabricacao_impressoras', 'fabricacao_max_impressora', 'fabricacao_segundos', 'fabricacao_produto_id', 'percentual_bonus_acao', 'percentual_bonus_p1', 'meta_p1', 'limite_itens_p1', 'meta_acao', 'percentual_membro', 'atualizado_em']) then
    raise exception 'Só o DEV pode alterar as configurações do Discord e do site.';
  end if;
  -- Gestão (líder): permissões, cargos que acessam o painel, nome da organização, moeda, comissão e agendamento do relatório.
  if auth.uid() is not null and (new.permissoes is distinct from old.permissoes or new.cargos_admin is distinct from old.cargos_admin
       or new.nome_organizacao is distinct from old.nome_organizacao or new.moeda is distinct from old.moeda
       or new.percentual_comissao is distinct from old.percentual_comissao
       or new.relatorio_automatico is distinct from old.relatorio_automatico
       or new.relatorio_dia is distinct from old.relatorio_dia or new.relatorio_hora is distinct from old.relatorio_hora
       or new.lavagem_maquinas is distinct from old.lavagem_maquinas or new.lavagem_max_maquina is distinct from old.lavagem_max_maquina
       or new.fabricacao_impressoras is distinct from old.fabricacao_impressoras
       or new.fabricacao_max_impressora is distinct from old.fabricacao_max_impressora
       or new.fabricacao_segundos is distinct from old.fabricacao_segundos
       or new.fabricacao_produto_id is distinct from old.fabricacao_produto_id
       or new.percentual_bonus_acao is distinct from old.percentual_bonus_acao
       or new.percentual_bonus_p1 is distinct from old.percentual_bonus_p1
       or new.percentual_membro is distinct from old.percentual_membro
       or new.limite_itens_p1 is distinct from old.limite_itens_p1
       or new.meta_p1 is distinct from old.meta_p1 or new.meta_acao is distinct from old.meta_acao)
     and not public._e_lider() then
    raise exception 'Só o líder pode alterar a gestão de acessos e permissões.';
  end if;

  -- Troca de servidor: recomeça do zero. Apaga as vendas (ranking e relatórios saem delas), os pagamentos,
  -- as notificações (🔔), os webhooks e tudo do Discord antigo. Ficam produtos, parcerias, usuários e perfis.
  if new.discord_servidor_id is distinct from old.discord_servidor_id then
    truncate public.venda_itens, public.vendas, public.pagamentos, public.novidades, public.acoes, public.metas_p1, public.p1_retiradas,
      public.acoes_agendadas, public.acoes_escalados restart identity;
    new.discord_canal_escalacoes := null;
    new.webhook_vendas := null;
    new.webhook_acoes := null;
    new.webhook_p1 := null;
    new.webhook_relatorios := null;
    new.webhook_pagamentos := null;
    new.webhook_prints := null;
    new.webhook_lavagens := null;
    delete from public.discord_cargos where true;
    delete from public.discord_membros where true;
    delete from public.discord_foruns where true;
    delete from public.discord_posts where true;
    delete from public.discord_estado where true;
    delete from public.discord_pedidos where true;
    delete from public.discord_emojis where true;
    update public.vendedores set cargos = '{}', nome_discord_em = null where true;
    if new.discord_categoria_parceiros is not distinct from old.discord_categoria_parceiros then
      new.discord_categoria_parceiros := null;
    end if;
  end if;
  -- Trocou a categoria do fórum: os fóruns e posts antigos ficam para trás.
  if new.discord_categoria_parceiros is distinct from old.discord_categoria_parceiros then
    delete from public.discord_foruns where true;
    delete from public.discord_posts where true;
    delete from public.discord_estado where true;
  end if;

  -- Novo dia/horário do relatório: se ainda não passou nesta semana, envia nesta semana.
  if new.relatorio_dia is distinct from old.relatorio_dia or new.relatorio_hora is distinct from old.relatorio_hora then
    new.relatorio_ultima_semana := public._semana_do_relatorio(new.relatorio_dia, new.relatorio_hora);
  end if;
  return new;
end;
$$;
drop trigger if exists configuracoes_antes on public.configuracoes;
create trigger configuracoes_antes before update on public.configuracoes
  for each row execute function public._configuracoes_antes();

-- Admins: cada um enxerga a própria linha (o site usa isso para saber se é admin).
grant select on public.admins to authenticated;
drop policy if exists admins_proprio on public.admins;
create policy admins_proprio on public.admins for select to authenticated
  using (user_id = auth.uid());

-- -----------------------------------------------------------------------------
-- Funções auxiliares
-- -----------------------------------------------------------------------------

create or replace function public._formatar_valor(p_valor numeric)
returns text
language sql stable
as $$
  -- Centavos só quando houver (R$ 0,16 · R$ 1,50 · R$ 66.000), como no site; até R$ 99 trilhões.
  select coalesce((select moeda from public.configuracoes where id = 1), 'R$ ')
    || translate(to_char(x.v, case when x.v = trunc(x.v) then 'FM999,999,999,999,990' else 'FM999,999,999,999,990.00' end), ',.', '.,')
  from (select round(coalesce(p_valor, 0), 2) as v) x;
$$;

-- Segunda-feira (fuso de Brasília) da semana que contém a data.
create or replace function public._inicio_semana(p_data date)
returns date
language sql immutable
as $$ select date_trunc('week', p_data)::date; $$;

-- Comissões sem centavos: arredonda as das vendas de semanas ainda não pagas (as pagas ficam como foram pagas).
update public.venda_itens i set comissao = round(i.comissao)
from public.vendas v
where v.id = i.venda_id and i.comissao <> round(i.comissao)
  and not exists (select 1 from public.pagamentos p where p.vendedor_id = v.vendedor_id
                  and p.semana_inicio = public._inicio_semana((v.criado_em at time zone 'America/Sao_Paulo')::date));
update public.vendas v set comissao = x.soma
from (select venda_id, sum(comissao) soma from public.venda_itens group by venda_id) x
where x.venda_id = v.id and v.comissao <> round(v.comissao) and x.soma = round(x.soma)
  and not exists (select 1 from public.pagamentos p where p.vendedor_id = v.vendedor_id
                  and p.semana_inicio = public._inicio_semana((v.criado_em at time zone 'America/Sao_Paulo')::date));

-- Semana a marcar como "já enviada" para um dia/horário: a atual se o horário desta semana já passou.
create or replace function public._semana_do_relatorio(p_dia int, p_hora time)
returns date
language sql stable
as $$
  -- Semana do último horário de envio que já passou (o desta semana ou o da anterior): marcado como já tratado.
  select case when (public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date) + (p_dia - 1)) + p_hora
                   <= (now() at time zone 'America/Sao_Paulo')
              then public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date)
              else public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date) - 7 end;
$$;
update public.configuracoes set relatorio_ultima_semana = public._semana_do_relatorio(relatorio_dia, relatorio_hora)
where id = 1 and relatorio_ultima_semana is null;

-- Endereço completo de uma imagem do site para o Discord (que não mostra SVG: usa o PNG de mesmo nome).
create or replace function public._url_imagem(p_imagem text)
returns text
language sql stable
as $$
  select case
    when coalesce(btrim(p_imagem), '') = '' then null
    when p_imagem ~ '^https://' then p_imagem
    else rtrim((select site_url from public.configuracoes where id = 1), '/') || '/'
         || regexp_replace(regexp_replace(p_imagem, '^(\./|/)+', ''), '\.svg$', '.png')
  end;
$$;

-- Nome de produto normalizado (sem acento, minúsculo, hífens) para agrupar os fóruns.
create or replace function public._chave_produto(p_nome text)
returns text
language sql immutable
as $$
  select trim(both '-' from regexp_replace(lower(translate(coalesce(p_nome, ''),
    'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñ',
    'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNn')), '[^a-z0-9]+', '-', 'g'));
$$;

-- Vendedor logado; erro NAO_CADASTRADO se o Discord dele não estiver cadastrado.
create or replace function public._exigir_vendedor()
returns public.vendedores
language plpgsql stable security definer
set search_path = public
as $$
declare
  v public.vendedores := public._vendedor_atual();
begin
  if v.id is null then
    raise exception 'NAO_CADASTRADO' using hint = 'Peça a um administrador para cadastrar seu ID do Discord.';
  end if;
  return v;
end;
$$;

-- -----------------------------------------------------------------------------
-- Calculadora (usuário logado com o Discord)
-- -----------------------------------------------------------------------------

-- Quem é o usuário logado: usado pelo site logo após o login.
create or replace function public.meu_perfil()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object(
    'discord_id', public._discord_id(),
    'cadastrado', v.id is not null,
    'id', v.id,
    'nome', coalesce(v.nome_discord, v.nome),
    'admin', public.is_admin(),
    'admin_manual', coalesce(v.admin, false),
    'lider', public._e_lider(),
    'dev', public._e_dev(),
    'perfil', (select nome from public.perfis where id = v.perfil_id),
    'id_pagamento', v.id_pagamento,
    -- Sem cadastro ativo: o cadastro existe mas foi desativado? E o pedido de cadastro (pendente/recusado)?
    'desativado', v.id is null and exists (select 1 from public.vendedores x where x.discord_id = public._discord_id()),
    'solicitacao', case when v.id is null then (
      select jsonb_build_object('status', s.status, 'motivo', s.motivo, 'criado_em', s.criado_em, 'decidido_em', s.decidido_em,
                                'nome', s.nome, 'id_pagamento', s.id_pagamento, 'mensagem', s.mensagem)
      from public.solicitacoes_cadastro s where s.discord_id = public._discord_id()) end,
    'permissoes', (select coalesce(jsonb_object_agg(p, p = any (m.lista)), '{}'::jsonb)
                   from unnest(public._permissoes_validas()) p, (select public._minhas_permissoes() as lista) m)
  )
  from (select (public._vendedor_atual()).*) v;
$$;

-- Novidades (preços, produtos e parcerias) desde a última vez que o usuário viu.
-- p_todas: as últimas 30 dos últimos 30 dias, marcando quais são novas.
-- A notificação é para este usuário? (publicada e para todos, para ele ou para um cargo que ele tem)
create or replace function public._novidade_para_mim(n public.novidades, v public.vendedores)
returns boolean
language sql stable
as $$
  select n.publicada and (
       (n.para_vendedor is null and n.para_cargo is null)
    or n.para_vendedor = v.id
    or n.para_cargo = any (coalesce(v.cargos, '{}')));
$$;

create or replace function public.minhas_novidades(p_todas boolean default false)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  v public.vendedores := public._vendedor_atual();
  v_desde timestamptz;
begin
  if v.id is null then return jsonb_build_object('novas', 0, 'itens', '[]'::jsonb); end if;
  v_desde := coalesce(v.novidades_vistas_em, greatest(v.criado_em, now() - interval '7 days'));
  return jsonb_build_object(
    'novas', (select count(*) from public.novidades n where n.criado_em > v_desde and public._novidade_para_mim(n, v)),
    'itens', coalesce((
      select jsonb_agg(jsonb_build_object('tipo', n.tipo, 'titulo', n.titulo, 'descricao', n.descricao, 'autor', n.autor,
                                          'individual', n.para_vendedor is not null, 'cargo', n.para_cargo is not null,
                                          'criado_em', n.criado_em, 'nova', n.criado_em > v_desde) order by n.criado_em desc, n.id desc)
      from (select * from public.novidades n
            where n.criado_em > case when p_todas then now() - interval '30 days' else v_desde end
              and public._novidade_para_mim(n, v)
            order by n.criado_em desc, n.id desc limit 30) n), '[]'::jsonb));
end;
$$;

-- O próprio usuário cadastra (ou corrige) o ID em que recebe as comissões.
create or replace function public.salvar_meu_id_pagamento(p_id_pagamento text)
returns text
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v public.vendedores := public._exigir_vendedor();
  v_pag text := regexp_replace(btrim(coalesce(p_id_pagamento, '')), '\s+', ' ', 'g');
begin
  if v_pag = '' then raise exception 'Informe o ID para pagamento.'; end if;
  if length(v_pag) > 40 then raise exception 'O ID para pagamento pode ter no máximo 40 caracteres.'; end if;
  update public.vendedores set id_pagamento = v_pag where id = v.id;
  return v_pag;
end;
$$;

create or replace function public.marcar_novidades_vistas()
returns void
language sql volatile security definer
set search_path = public
as $$
  update public.vendedores set novidades_vistas_em = now() where id = (public._vendedor_atual()).id;
$$;

-- Aviso automático de produto/parceria: fica pendente (não aparece para ninguém) até quem fez a alteração
-- escolher "Notificar" ou "Não notificar" no painel. Jobs e SQL Editor (sem usuário) não geram aviso.
-- A mesma alteração salva em partes (dados e depois imagens) vira um aviso só (bd.ref = produto:<id> / parceria:<id>).
create or replace function public._novidade(p_tipo text, p_titulo text, p_descricao text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_ref text := nullif(current_setting('bd.ref', true), '');
  v_titulo text := left(p_titulo, 120);
  a public.novidades;
begin
  if auth.uid() is null then return; end if;
  if v_ref is not null then
    select * into a from public.novidades
    where not publicada and ref = v_ref and autor_uid = auth.uid() and criado_em > now() - interval '30 minutes'
    order by id desc limit 1;
    if a.id is not null and v_titulo like '%atualizad%' then
      if a.titulo = v_titulo then
        update public.novidades set descricao = left(concat_ws(' · ', a.descricao, p_descricao), 500) where id = a.id;
        return;
      elsif a.titulo ~ '^(Nova|Novo) ' then
        return; -- acabou de ser cadastrado: os detalhes salvos em seguida já fazem parte do cadastro
      end if;
    end if;
  end if;
  insert into public.novidades (tipo, titulo, descricao, publicada, autor_uid, autor, ref)
  values (p_tipo, v_titulo, left(p_descricao, 500), false, auth.uid(), public._nome_logado(), v_ref);
end;
$$;

-- Avisos que eu gerei e ainda esperam a decisão (o painel pergunta logo depois de salvar).
create or replace function public.novidades_pendentes()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'tipo', tipo, 'titulo', titulo, 'descricao', descricao) order by id), '[]'::jsonb)
  from public.novidades
  where not publicada and autor_uid = auth.uid() and criado_em > now() - interval '1 day';
$$;

-- Notificar (todos passam a ver, com a mensagem opcional) ou descartar os avisos pendentes.
create or replace function public.decidir_novidades(p_ids bigint[], p_notificar boolean, p_mensagem text default null)
returns int
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_msg text := nullif(btrim(coalesce(p_mensagem, '')), '');
  n int;
begin
  if auth.uid() is null then raise exception 'Entre com o Discord.'; end if;
  if length(v_msg) > 300 then raise exception 'A mensagem pode ter no máximo 300 caracteres.'; end if;
  if p_notificar then
    update public.novidades
    set publicada = true, criado_em = now(), descricao = left(concat_ws(' · ', descricao, v_msg), 500)
    where id = any (coalesce(p_ids, '{}')) and not publicada and autor_uid = auth.uid();
  else
    delete from public.novidades where id = any (coalesce(p_ids, '{}')) and not publicada and autor_uid = auth.uid();
  end if;
  get diagnostics n = row_count;
  return n;
end;
$$;

-- Mensagem manual (aba Gestão): para todos, para um cargo do Discord ou para um usuário.
create or replace function public.enviar_notificacao(p_alvo text, p_destino text, p_titulo text, p_mensagem text)
returns int
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_titulo text := regexp_replace(btrim(coalesce(p_titulo, '')), '\s+', ' ', 'g');
  v_msg text := nullif(btrim(coalesce(p_mensagem, '')), '');
  v_vend uuid;
  v_cargo text;
  v_qtd int;
begin
  if not public.tem_permissao('enviar_notificacoes') then raise exception 'Você não tem permissão para enviar notificações.'; end if;
  if length(v_titulo) < 3 then raise exception 'Escreva um título (3 letras ou mais).'; end if;
  if length(v_titulo) > 120 then raise exception 'O título pode ter no máximo 120 caracteres.'; end if;
  if length(v_msg) > 500 then raise exception 'A mensagem pode ter no máximo 500 caracteres.'; end if;
  if p_alvo = 'usuario' then
    select id into v_vend from public.vendedores where id::text = p_destino and ativo;
    if v_vend is null then raise exception 'Escolha um usuário ativo.'; end if;
    v_qtd := 1;
  elsif p_alvo = 'cargo' then
    if coalesce(p_destino, '') !~ '^\d{17,20}$' then raise exception 'Escolha um cargo.'; end if;
    v_cargo := p_destino;
    select count(*) into v_qtd from public.vendedores where ativo and v_cargo = any (cargos);
  elsif p_alvo = 'todos' then
    select count(*) into v_qtd from public.vendedores where ativo;
  else
    raise exception 'Escolha para quem enviar.';
  end if;
  insert into public.novidades (tipo, titulo, descricao, publicada, autor_uid, autor, para_vendedor, para_cargo)
  values ('mensagem', v_titulo, v_msg, true, auth.uid(), public._nome_logado(), v_vend, v_cargo);
  return v_qtd;
end;
$$;

-- Avisos automáticos quando um produto ou preço muda pelo site (migrações e jobs do banco não avisam).
create or replace function public._produto_novidade()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  v_mudou text[] := '{}';
begin
  if auth.uid() is null then return null; end if;
  perform set_config('bd.ref', 'produto:' || coalesce(new.id, old.id)::text, true);
  if tg_op = 'INSERT' then
    if new.ativo then
      perform public._novidade('produto', 'Novo produto: ' || new.nome,
        'Pista ' || public._formatar_valor(new.preco_sem_parceria) || ' · Parceria ' || public._formatar_valor(new.preco_com_parceria));
    end if;
    return null;
  end if;
  if tg_op = 'DELETE' then
    if old.ativo then perform public._novidade('produto', 'Produto removido: ' || old.nome, null); end if;
    return null;
  end if;
  if old.ativo and not new.ativo then
    perform public._novidade('produto', 'Produto retirado da calculadora: ' || new.nome, null);
    return null;
  end if;
  if new.ativo and not old.ativo then
    perform public._novidade('produto', 'Produto de volta: ' || new.nome,
      'Pista ' || public._formatar_valor(new.preco_sem_parceria) || ' · Parceria ' || public._formatar_valor(new.preco_com_parceria));
    return null;
  end if;
  if not new.ativo then return null; end if;
  if new.preco_sem_parceria is distinct from old.preco_sem_parceria or new.preco_com_parceria is distinct from old.preco_com_parceria then
    perform public._novidade('preco', 'Preço atualizado: ' || new.nome,
      concat_ws(' · ',
        case when new.preco_sem_parceria is distinct from old.preco_sem_parceria
          then 'Pista ' || public._formatar_valor(old.preco_sem_parceria) || ' → ' || public._formatar_valor(new.preco_sem_parceria) end,
        case when new.preco_com_parceria is distinct from old.preco_com_parceria
          then 'Parceria ' || public._formatar_valor(old.preco_com_parceria) || ' → ' || public._formatar_valor(new.preco_com_parceria) end));
  end if;
  if new.servico and old.servico and (new.taxa_maquina is distinct from old.taxa_maquina
                      or new.taxa_secagem is distinct from old.taxa_secagem
                      or new.taxa_pista is distinct from old.taxa_pista
                      or new.taxa_parceria is distinct from old.taxa_parceria) then
    perform public._novidade('preco', 'Valores atualizados: ' || new.nome, 'Bruto de ' || public._formatar_valor(100000) || ' na pista: '
      || public._valores_servico(100000, old.taxa_maquina, old.taxa_secagem, old.taxa_pista) || ' → '
      || public._valores_servico(100000, new.taxa_maquina, new.taxa_secagem, new.taxa_pista));
  end if;
  if new.nome is distinct from old.nome then v_mudou := v_mudou || ('nome (antes: ' || old.nome || ')'); end if;
  if new.serve_para is distinct from old.serve_para then v_mudou := v_mudou || 'descrição'::text; end if;
  if new.craft is distinct from old.craft then v_mudou := v_mudou || 'craft'::text; end if;
  if new.permite_parceria is distinct from old.permite_parceria then
    v_mudou := v_mudou || (case when new.permite_parceria then 'preço de parceria liberado' else 'sem preço de parceria (cobra o de pista)' end);
  end if;
  if new.categoria is distinct from old.categoria then v_mudou := v_mudou || ('categoria: ' || new.categoria); end if;
  if new.imagem is distinct from old.imagem or new.icone is distinct from old.icone then v_mudou := v_mudou || 'imagem'::text; end if;
  if array_length(v_mudou, 1) > 0 then
    perform public._novidade('produto', 'Produto atualizado: ' || new.nome, 'Alterado: ' || array_to_string(v_mudou, ', ') || '.');
  end if;
  return null;
end;
$$;
drop trigger if exists produto_novidade on public.produtos;
create trigger produto_novidade after insert or update or delete on public.produtos
  for each row execute function public._produto_novidade();

-- Monta e envia (de forma assíncrona) o aviso de venda para o Discord.
create or replace function public._notificar_venda(p_venda_id uuid)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v public.vendas;
  v_discord text;
  v_itens text;
  v_campos jsonb;
  v_corpo jsonb;
  v_serv int;
  v_lavado numeric;
  v_custo numeric;
  v_cliente numeric;
  v_org numeric;
begin
  select * into c from public.configuracoes where id = 1;
  if not c.notificar_vendas or coalesce(c.webhook_vendas, '') = '' then
    return;
  end if;

  select * into v from public.vendas where id = p_venda_id;
  select discord_id into v_discord from public.vendedores where id = v.vendedor_id;

  select string_agg(coalesce('<:' || e.nome || ':' || e.emoji_id || '> ', i.icone || ' ', '')
                    || case when i.valor_bruto is not null then '**' || i.produto_nome || '**'
                         else '**' || i.quantidade || '× ' || i.produto_nome || '** · ' || public._formatar_valor(i.subtotal) end,
                    E'\n' order by i.id)
    into v_itens
    from public.venda_itens i left join public.discord_emojis e on e.produto_id = i.produto_id
    where i.venda_id = v.id;


  select count(*), sum(valor_bruto), sum(coalesce(valor_maquina, 0) + coalesce(valor_secagem, 0)), sum(valor_cliente), sum(subtotal)
    into v_serv, v_lavado, v_custo, v_cliente, v_org
    from public.venda_itens where venda_id = v.id and valor_bruto is not null;
  -- Duas informações por linha, com uma coluna vazia no meio para afastar uma da outra e uma linha no topo e entre os grupos.
  v_campos := jsonb_build_array(
    jsonb_build_object('name', repeat('─', 30), 'value', chr(8203), 'inline', false),
    jsonb_build_object('name', '👤 Vendedor', 'value', v.vendedor_nome, 'inline', true),
    jsonb_build_object('name', chr(8203), 'value', chr(8203), 'inline', true),
    jsonb_build_object('name', case when v.membro then '🐉 Membro' when v.com_parceria then '🤝 Parceria' else '🛣️ Pista' end,
      'value', coalesce(nullif(v.cliente, ''), nullif(v.parceria_nome, ''), '—'), 'inline', true));
  if v_serv > 0 then
    v_campos := v_campos || jsonb_build_array(
      jsonb_build_object('name', repeat('─', 30), 'value', chr(8203), 'inline', false),
      jsonb_build_object('name', '🫧 Valor lavado', 'value', public._formatar_valor(v_lavado), 'inline', true),
      jsonb_build_object('name', chr(8203), 'value', chr(8203), 'inline', true),
      jsonb_build_object('name', '💸 Custo', 'value', public._formatar_valor(v_custo), 'inline', true),
      jsonb_build_object('name', repeat('─', 30), 'value', chr(8203), 'inline', false),
      jsonb_build_object('name', '💵 Cliente', 'value', '**' || public._formatar_valor(v_cliente) || '**', 'inline', true),
      jsonb_build_object('name', chr(8203), 'value', chr(8203), 'inline', true),
      jsonb_build_object('name', '🏦 Org (painel)', 'value', '**' || public._formatar_valor(v_org) || '**', 'inline', true));
  end if;
  v_campos := v_campos || jsonb_build_array(
    jsonb_build_object('name', repeat('─', 30), 'value', chr(8203), 'inline', false),
    jsonb_build_object('name', '🤑 Comissão', 'value', public._formatar_valor(v.comissao), 'inline', true));
  if v_serv = 0 or v.total <> v_org then
    v_campos := v_campos || jsonb_build_object('name', chr(8203), 'value', chr(8203), 'inline', true)
                         || jsonb_build_object('name', '💰 Total', 'value', '**' || public._formatar_valor(v.total) || '**', 'inline', true);
  end if;
  if coalesce(v.observacao, '') <> '' then
    v_campos := v_campos || jsonb_build_object('name', '📝 Observação', 'value', left(v.observacao, 1024));
  end if;

  v_corpo := jsonb_build_object(
    'username', c.nome_organizacao || ' — Vendas',
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb),
    'embeds', jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
      'title', '🧾 Venda #' || v.numero,
      'color', case when v.com_parceria then 3447003 else 2001125 end,
      'description', left(coalesce(v_itens, '—'), 4000),
      'fields', v_campos,
      'thumbnail', jsonb_build_object('url', public._url_imagem('img/logo.png')),
      'footer', jsonb_build_object('text', 'Calculadora ' || c.nome_organizacao, 'icon_url', public._url_imagem('img/logo.png')),
      'timestamp', to_char(v.criado_em at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
    )))
  );

  -- Marca o vendedor (em spoiler, discreto) se ele tiver ID do Discord.
  if v_discord is not null then
    v_corpo := v_corpo || jsonb_build_object(
      'content', '||<@' || v_discord || '>||',
      'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb, 'users', jsonb_build_array(v_discord))
    );
  end if;

  perform net.http_post(url := c.webhook_vendas, body := v_corpo);
exception when others then
  -- Falha no Discord nunca deve impedir o registro da venda.
  raise warning 'Falha ao notificar venda %: %', p_venda_id, sqlerrm;
end;
$$;

-- Registra a venda em nome do usuário logado. Preços, comissão e craft são sempre
-- calculados aqui, a partir da tabela produtos, para que ninguém consiga alterar
-- valores pelo navegador.
-- p_itens: [{ "produto_id": "uuid", "quantidade": 3 }, ...]
create or replace function public.registrar_venda(
  p_itens jsonb,
  p_parceria_id uuid default null,
  p_cliente text default null,
  p_observacao text default null
)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_vendedor public.vendedores;
  v_parceria public.parcerias;
  v_com boolean := p_parceria_id is not null;
  v_pct numeric := coalesce((select percentual_comissao from public.configuracoes where id = 1), 0.15);
  -- Venda para membro (só pela venda da lavagem, registrar_venda_lavagem): taxa de membro e sem comissão.
  v_membro boolean := coalesce(current_setting('bd.venda_membro', true), '') = 'on';
  -- Percentual de membro combinado na lavagem (nunca cobra menos que o custo).
  v_taxa_membro numeric := coalesce(nullif(current_setting('bd.taxa_membro', true), '')::numeric, 0);
  -- Percentual da lavagem das máquinas que lavaram (registrar_venda_lavagem); sem ele, o do cadastro do serviço.
  v_taxa_lav numeric := nullif(current_setting('bd.taxa_lavagem', true), '')::numeric;
  v_id uuid;
  v_numero bigint;
  v_total numeric(16, 2);
  v_comissao numeric(16, 2);
  v_linhas jsonb;
  v_esperados int;
begin
  v_vendedor := public._exigir_vendedor();
  if not public.tem_permissao('registrar_venda') then
    raise exception 'Seu perfil não registra vendas (só visualiza a calculadora).';
  end if;

  if v_com then
    select * into v_parceria from public.parcerias where id = p_parceria_id and ativo;
    if not found then
      raise exception 'Parceria não encontrada ou inativa.';
    end if;
  end if;

  if p_itens is null or jsonb_typeof(p_itens) <> 'array' then
    raise exception 'Lista de itens inválida.';
  end if;

  if exists (select 1 from jsonb_to_recordset(p_itens) as i (quantidade bigint) where i.quantidade > 999999999) then
    raise exception 'A quantidade máxima por item é 999.999.999.';
  end if;

  -- Produtos de fila (serviço de lavagem e os marcados "vai para a fila"): entram na fila pela calculadora e a venda é
  -- registrada ao concluir (registrar_venda_lavagem / registrar_venda_fabricacao ligam a marca bd.venda_lavagem só
  -- durante a própria chamada).
  if coalesce(current_setting('bd.venda_lavagem', true), '') <> 'on' and exists (
    select 1 from jsonb_to_recordset(p_itens) as i (produto_id uuid, quantidade bigint)
    join public.produtos p on p.id = i.produto_id where (p.servico or p.vai_fila) and i.quantidade > 0) then
    raise exception 'Este produto vai para a fila de fabricação: use Adicionar à fila de fabricação na calculadora. A venda é registrada ao concluir.';
  end if;

  if v_membro and (v_com or exists (
    select 1 from jsonb_to_recordset(p_itens) as i (produto_id uuid, quantidade bigint)
    join public.produtos p on p.id = i.produto_id where not p.servico and i.quantidade > 0)) then
    raise exception 'A venda para membro vale só para a lavagem (sem parceria).';
  end if;

  -- Serviço: quantidade × preço bruto (pista ou parceria); a conta (máquina, organização, cliente) é feita sobre o bruto total.
  -- Comissão: percentual sobre o valor vendido (o subtotal: preço de pista na pista, de parceria na parceria; no serviço,
  -- a parte da organização). Venda para membro não tem comissão.
  select coalesce(jsonb_agg(x), '[]'::jsonb),
         coalesce(sum(x.subtotal), 0),
         coalesce(sum(x.comissao), 0)
    into v_linhas, v_total, v_comissao
  from (
    select y.*, round(y.subtotal * case when v_membro then 0 else v_pct end) as comissao
    from (
    select q.produto_id, p.nome, p.icone, q.quantidade,
           case when p.servico then round(s.valor_organizacao / q.quantidade, 2)
                when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end as preco,
           case when p.servico then s.valor_organizacao
                else q.quantidade * (case when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end) end as subtotal,
           p.craft as craft_un,
           case when p.servico then q.quantidade * (case when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end) end as valor_bruto,
           case when p.servico then round(coalesce(v_taxa_lav, p.taxa_maquina), 2) end as taxa_maquina, p.taxa_secagem,
           case when p.servico then (case when v_membro then greatest(v_taxa_membro, public._taxa_custo(q.quantidade * p.preco_sem_parceria, s.valor_maquina, s.valor_secagem))
                                          when v_com and p.permite_parceria then p.taxa_parceria else p.taxa_pista end) end as taxa_cliente,
           s.valor_maquina, s.valor_secagem, s.valor_cliente
    from (select i.produto_id, sum(i.quantidade)::int as quantidade
          from jsonb_to_recordset(p_itens) as i (produto_id uuid, quantidade bigint)
          where i.quantidade > 0 group by i.produto_id) q
    join public.produtos p on p.id = q.produto_id and p.ativo
    left join lateral public._calculo_servico(q.quantidade * (case when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end),
                                              coalesce(v_taxa_lav, p.taxa_maquina), p.taxa_secagem,
                                              case when v_membro then v_taxa_membro when v_com and p.permite_parceria then p.taxa_parceria else p.taxa_pista end, v_membro) s on p.servico
    ) y
  ) x;

  select count(distinct i.produto_id) into v_esperados
  from jsonb_to_recordset(p_itens) as i (produto_id uuid, quantidade int)
  where i.quantidade > 0;

  if v_esperados = 0 then
    raise exception 'Adicione pelo menos um item.';
  end if;
  if jsonb_array_length(v_linhas) <> v_esperados then
    raise exception 'Algum produto da venda não está mais disponível. Recarregue a página.';
  end if;

  insert into public.vendas (vendedor_id, vendedor_nome, parceria_id, parceria_nome, com_parceria, membro, cliente, total, comissao, observacao)
  -- Na parceria, o cliente é o próprio parceiro; na pista, o cliente é opcional.
  values (v_vendedor.id, coalesce(v_vendedor.nome_discord, v_vendedor.nome), v_parceria.id, v_parceria.nome, v_com, v_membro,
          case when v_com then v_parceria.nome else nullif(left(trim(coalesce(p_cliente, '')), 60), '') end,
          v_total, v_comissao,
          nullif(left(trim(coalesce(p_observacao, '')), 300), ''))
  returning id, numero into v_id, v_numero;

  insert into public.venda_itens (venda_id, produto_id, produto_nome, icone, quantidade, preco_unitario, subtotal, comissao, craft,
                                  valor_bruto, taxa_maquina, taxa_secagem, taxa_cliente, valor_maquina, valor_secagem, valor_cliente)
  select v_id, l.produto_id, l.nome, l.icone, l.quantidade, l.preco, l.subtotal, l.comissao,
         public._craft_total(l.craft_un, l.quantidade),
         l.valor_bruto, l.taxa_maquina, l.taxa_secagem, l.taxa_cliente, l.valor_maquina, l.valor_secagem, l.valor_cliente
  from jsonb_to_recordset(v_linhas) as l (produto_id uuid, nome text, icone text, quantidade int, preco numeric,
                                          subtotal numeric, comissao numeric, craft_un jsonb, valor_bruto numeric, taxa_maquina numeric,
                                          taxa_secagem numeric, taxa_cliente numeric, valor_maquina numeric, valor_secagem numeric,
                                          valor_cliente numeric)
  order by l.nome;

  perform public._notificar_venda(v_id);

  return jsonb_build_object('id', v_id, 'numero', v_numero, 'total', v_total, 'comissao', v_comissao,
    'pago_cliente', (select sum(valor_cliente) from public.venda_itens where venda_id = v_id));
end;
$$;

-- Ranking de vendedores do período (datas no fuso de Brasília; p_inicio nulo = desde o começo).
-- Qualquer vendedor cadastrado pode ver. Não mostra comissão.
create or replace function public.ranking_vendedores(p_inicio date, p_fim date)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_eu uuid := (public._vendedor_atual()).id;
  v_ini timestamptz := coalesce(p_inicio, date '2000-01-01')::timestamp at time zone 'America/Sao_Paulo';
  v_fim timestamptz := (coalesce(p_fim, (now() at time zone 'America/Sao_Paulo')::date) + 1)::timestamp at time zone 'America/Sao_Paulo';
begin
  if v_eu is null and not public.is_admin() then
    raise exception 'NAO_CADASTRADO' using hint = 'Peça a um administrador para cadastrar seu ID do Discord.';
  end if;
  if not public.tem_permissao('ver_ranking') then
    raise exception 'Seu perfil não tem acesso ao ranking.';
  end if;
  return coalesce((
    select jsonb_agg(x order by x.posicao, x.nome)
    from (
      select rank() over (order by sum(ve.total) desc) as posicao,
             coalesce(max(vd.nome_discord), max(vd.nome), max(ve.vendedor_nome)) as nome,
             max(vd.avatar) as avatar,
             count(*) as vendas,
             coalesce(sum(it.qtd), 0) as itens,
             sum(ve.total) as total,
             ve.vendedor_id = v_eu as eu
      from public.vendas ve
      left join public.vendedores vd on vd.id = ve.vendedor_id
      -- itens: só produtos; no serviço de lavagem (valor_bruto preenchido) a quantidade é dinheiro, não item
      left join lateral (select sum(i.quantidade) as qtd from public.venda_itens i where i.venda_id = ve.id and i.valor_bruto is null) it on true
      where not ve.cancelada and ve.criado_em >= v_ini and ve.criado_em < v_fim
      group by ve.vendedor_id
    ) x), '[]'::jsonb);
end;
$$;

-- Resumo da semana atual do próprio vendedor (mostrado na calculadora).
create or replace function public.minha_semana()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_vendedor public.vendedores;
  v_inicio timestamptz := (public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date))::timestamp at time zone 'America/Sao_Paulo';
  v_res jsonb;
begin
  v_vendedor := public._exigir_vendedor();
  select jsonb_build_object('quantidade', count(*), 'total', coalesce(sum(total), 0), 'comissao', coalesce(sum(comissao), 0))
    into v_res
    from public.vendas
   where vendedor_id = v_vendedor.id and not cancelada and criado_em >= v_inicio;
  -- bônus das ações e metas de P1 registradas na semana
  v_res := v_res || jsonb_build_object('bonus',
    coalesce((select sum(p.parte) from public._acoes_partes(v_inicio, v_inicio + interval '7 days') p
              where p.vendedor_id = v_vendedor.id), 0)
    + coalesce((select sum(p.parte) from public._metas_p1_partes(v_inicio, v_inicio + interval '7 days') p
                where p.vendedor_id = v_vendedor.id), 0));
  return v_res;
end;
$$;


-- -----------------------------------------------------------------------------
-- Painel administrativo (papel authenticated + admin)
-- -----------------------------------------------------------------------------

drop function if exists public.salvar_vendedor(uuid, text, text, boolean, boolean);
create or replace function public.salvar_vendedor(
  p_id uuid,
  p_nome text,
  p_discord_id text,
  p_ativo boolean,
  p_admin boolean,
  p_perfil_id uuid default null,
  p_id_pagamento text default null
)
returns uuid
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_discord text := trim(coalesce(p_discord_id, ''));
  v_pag text := nullif(btrim(coalesce(p_id_pagamento, '')), '');
  v_atual public.vendedores;
  v_proprio boolean := false;
  v_perms_perfil text[];
begin
  if not public.tem_permissao('gerenciar_vendedores') then
    raise exception 'Você não tem permissão para gerenciar usuários.';
  end if;
  if p_id is not null then
    select * into v_atual from public.vendedores where id = p_id;
    if v_atual.id is null then raise exception 'Usuário não encontrado.'; end if;
    v_proprio := v_atual.discord_id = public._discord_id();
  end if;
  -- Administrador manual = líder: só um líder pode dar ou tirar.
  if coalesce(p_admin, false) is distinct from coalesce(v_atual.admin, false) and not public._e_lider() then
    raise exception 'Só o líder pode marcar ou desmarcar administrador manual.';
  end if;
  if v_discord !~ '^\d{17,20}$' then
    raise exception 'ID do Discord inválido: deve ter de 17 a 20 números.';
  end if;
  if length(v_pag) > 40 then
    raise exception 'O ID para pagamento pode ter no máximo 40 caracteres.';
  end if;
  if exists (select 1 from public.vendedores where discord_id = v_discord and id is distinct from p_id) then
    raise exception 'Já existe um cadastro com este ID do Discord.';
  end if;
  if p_perfil_id is not null and not exists (select 1 from public.perfis where id = p_perfil_id) then
    raise exception 'Perfil não encontrado.';
  end if;
  -- Perfil: quem não é líder não muda o próprio perfil e só dá perfis com permissões que ele mesmo tem.
  if p_perfil_id is distinct from v_atual.perfil_id and not public._e_lider() then
    if v_proprio then
      raise exception 'Você não pode mudar o seu próprio perfil.';
    end if;
    select permissoes into v_perms_perfil from public.perfis where id = p_perfil_id;
    if not (coalesce(v_perms_perfil, '{}') <@ public._minhas_permissoes()) then
      raise exception 'Este perfil tem permissões que você não tem. Peça ao líder.';
    end if;
  end if;

  if p_id is null then
    insert into public.vendedores (nome, discord_id, ativo, admin, perfil_id, id_pagamento)
    values (trim(p_nome), v_discord, coalesce(p_ativo, true), coalesce(p_admin, false), p_perfil_id, v_pag)
    returning id into v_id;
  else
    -- Ninguém tira o próprio acesso (evita o painel ficar sem líder).
    if v_proprio and (p_ativo is false or v_discord <> public._discord_id()
        or (v_atual.admin and p_admin is false and not public._e_dev())) then
      raise exception 'Você não pode remover o seu próprio acesso.';
    end if;
    update public.vendedores
       set nome = trim(p_nome),
           discord_id = v_discord,
           ativo = coalesce(p_ativo, ativo),
           admin = coalesce(p_admin, admin),
           perfil_id = p_perfil_id,
           id_pagamento = v_pag
     where id = p_id
     returning id into v_id;
  end if;
  return v_id;
end;
$$;

-- -----------------------------------------------------------------------------
-- Solicitações de cadastro
-- -----------------------------------------------------------------------------

-- Quem entrou com o Discord e não tem cadastro pede o acesso (pedir de novo atualiza o pedido;
-- depois de uma recusa, volta a ficar pendente).
create or replace function public.solicitar_cadastro(p_nome text, p_id_pagamento text, p_mensagem text default null)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_discord text := public._discord_id();
  v_nome text := regexp_replace(btrim(coalesce(p_nome, '')), '\s+', ' ', 'g');
  v_pag text := nullif(btrim(coalesce(p_id_pagamento, '')), '');
  v_msg text := nullif(btrim(coalesce(p_mensagem, '')), '');
  v_ativo boolean;
  v_avatar text;
begin
  if v_discord is null then
    raise exception 'Entre com o Discord para pedir o cadastro.';
  end if;
  select ativo into v_ativo from public.vendedores where discord_id = v_discord;
  if found then
    if v_ativo then raise exception 'Você já está cadastrado. Atualize a página.'; end if;
    raise exception 'Seu cadastro foi desativado. Fale com a liderança.';
  end if;
  if length(v_nome) < 2 or length(v_nome) > 40 then
    raise exception 'O nome precisa ter de 2 a 40 caracteres.';
  end if;
  if v_pag is null then raise exception 'Informe o seu ID para pagamento.'; end if;
  if length(v_pag) > 40 then raise exception 'O ID para pagamento pode ter no máximo 40 caracteres.'; end if;
  if length(v_msg) > 300 then raise exception 'A mensagem pode ter no máximo 300 caracteres.'; end if;
  -- Foto da conta do Discord (só para quem aprova reconhecer a pessoa).
  select u.raw_user_meta_data->>'avatar_url' into v_avatar from auth.users u where u.id = auth.uid();
  if v_avatar !~ '^https://cdn\.discordapp\.com/' then v_avatar := null; end if;

  insert into public.solicitacoes_cadastro (discord_id, nome, id_pagamento, mensagem, avatar)
  values (v_discord, v_nome, v_pag, v_msg, v_avatar)
  on conflict (discord_id) do update
     set nome = excluded.nome, id_pagamento = excluded.id_pagamento, mensagem = excluded.mensagem,
         avatar = excluded.avatar, status = 'pendente', motivo = null, decidido_por = null,
         decidido_em = null, criado_em = now();
end;
$$;

-- Aprova o pedido: cria o cadastro com o perfil escolhido e avisa a pessoa (🔔 só para ela).
-- Quem não é líder só dá perfis com permissões que ele mesmo tem (igual ao cadastro de usuários).
create or replace function public.aprovar_cadastro(p_id uuid, p_perfil_id uuid, p_nome text default null, p_id_pagamento text default null)
returns uuid
language plpgsql volatile security definer
set search_path = public
as $$
declare
  s public.solicitacoes_cadastro;
  v_id uuid;
  v_nome text;
  v_pag text;
  v_perfil public.perfis;
begin
  if not public.tem_permissao('aprovar_cadastros') then
    raise exception 'Você não tem permissão para aprovar cadastros.';
  end if;
  select * into s from public.solicitacoes_cadastro where id = p_id and status = 'pendente' for update;
  if s.id is null then
    raise exception 'Pedido não encontrado: talvez outra pessoa já tenha decidido. Atualize a lista.';
  end if;
  v_nome := regexp_replace(btrim(coalesce(nullif(btrim(coalesce(p_nome, '')), ''), s.nome)), '\s+', ' ', 'g');
  v_pag := coalesce(nullif(btrim(coalesce(p_id_pagamento, '')), ''), s.id_pagamento);
  if length(v_nome) < 2 or length(v_nome) > 40 then raise exception 'O nome precisa ter de 2 a 40 caracteres.'; end if;
  if length(v_pag) > 40 then raise exception 'O ID para pagamento pode ter no máximo 40 caracteres.'; end if;
  if p_perfil_id is not null then
    select * into v_perfil from public.perfis where id = p_perfil_id;
    if v_perfil.id is null then raise exception 'Perfil não encontrado.'; end if;
    if not public._e_lider() and not (coalesce(v_perfil.permissoes, '{}') <@ public._minhas_permissoes()) then
      raise exception 'Este perfil tem permissões que você não tem. Escolha outro ou peça ao líder.';
    end if;
  end if;
  if exists (select 1 from public.vendedores where discord_id = s.discord_id) then
    delete from public.solicitacoes_cadastro where id = s.id;
    raise exception 'Já existe um cadastro com este ID do Discord (o pedido foi removido). Veja na lista de usuários.';
  end if;

  insert into public.vendedores (nome, discord_id, ativo, admin, perfil_id, id_pagamento, avatar)
  values (v_nome, s.discord_id, true, false, p_perfil_id, v_pag, s.avatar)
  returning id into v_id;
  delete from public.solicitacoes_cadastro where id = s.id;
  -- clock_timestamp: o aviso precisa ser "depois" do cadastro, criado nesta mesma transação.
  insert into public.novidades (tipo, titulo, descricao, publicada, autor_uid, autor, para_vendedor, criado_em)
  values ('mensagem', '✅ Cadastro aprovado',
          'Bem-vindo(a) à ' || coalesce((select nome_organizacao from public.configuracoes where id = 1), 'organização') || '!'
            || coalesce(' Seu perfil: ' || v_perfil.nome || '.', ''),
          true, auth.uid(), public._nome_logado(), v_id, clock_timestamp());
  return v_id;
end;
$$;

-- Recusa o pedido com um motivo (a pessoa vê o motivo ao entrar e pode pedir de novo).
create or replace function public.recusar_cadastro(p_id uuid, p_motivo text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_motivo text := nullif(btrim(coalesce(p_motivo, '')), '');
begin
  if not public.tem_permissao('aprovar_cadastros') then
    raise exception 'Você não tem permissão para recusar cadastros.';
  end if;
  if v_motivo is null or length(v_motivo) < 3 then raise exception 'Escreva o motivo da recusa.'; end if;
  if length(v_motivo) > 300 then raise exception 'O motivo pode ter no máximo 300 caracteres.'; end if;
  update public.solicitacoes_cadastro
     set status = 'recusada', motivo = v_motivo, decidido_por = public._nome_logado(), decidido_em = now()
   where id = p_id and status = 'pendente';
  if not found then
    raise exception 'Pedido não encontrado: talvez outra pessoa já tenha decidido. Atualize a lista.';
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- Acesso por código (sem Discord)
-- -----------------------------------------------------------------------------

-- Permissões de um cadastro (mesma soma de _minhas_permissoes, para outra pessoa).
create or replace function public._permissoes_de(p_vendedor_id uuid)
returns text[]
language sql stable security definer
set search_path = public
as $$
  select case
    when v.admin or exists (select 1 from public.devs d where d.discord_id = v.discord_id) then public._permissoes_validas()
    else coalesce((select array_agg(distinct x)
                     from public.perfis pf cross join unnest(pf.permissoes) x
                    where pf.padrao or pf.id = v.perfil_id or pf.cargos && v.cargos), '{}') end
  from public.vendedores v where v.id = p_vendedor_id;
$$;

-- Quem gera o código entra como aquela pessoa, então só vale para quem tem permissões que o gestor também tem.
create or replace function public._exigir_codigo_permitido(p_vendedor_id uuid)
returns public.vendedores
language plpgsql stable security definer
set search_path = public
as $$
declare
  v public.vendedores;
begin
  if not public.tem_permissao('gerenciar_vendedores') then
    raise exception 'Você não tem permissão para gerenciar usuários.';
  end if;
  select * into v from public.vendedores where id = p_vendedor_id;
  if v.id is null then raise exception 'Usuário não encontrado.'; end if;
  if exists (select 1 from public.devs d where d.discord_id = v.discord_id) and not public._e_dev() then
    raise exception 'Só o DEV gera código de acesso para o DEV.';
  end if;
  if not public._e_lider() then
    if v.admin then raise exception 'Só o líder gera código de acesso para um líder.'; end if;
    if not (coalesce(public._permissoes_de(v.id), '{}') <@ public._minhas_permissoes()) then
      raise exception 'Este usuário tem permissões que você não tem. Peça ao líder para gerar o código.';
    end if;
  end if;
  return v;
end;
$$;

-- Aparelhos conectados por código e código ainda válido (para a tela do usuário no painel).
create or replace function public.codigo_acesso_info(p_vendedor_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  perform public._exigir_codigo_permitido(p_vendedor_id);
  return jsonb_build_object(
    'aparelhos', (select count(*) from public.acessos_codigo where vendedor_id = p_vendedor_id),
    'codigo_expira_em', (select max(expira_em) from public.codigos_acesso
                          where vendedor_id = p_vendedor_id and usado_em is null and expira_em > now()));
end;
$$;

-- Gera um código novo (o anterior, se não foi usado, deixa de valer). Vale 24 h e uma vez só.
create or replace function public.gerar_codigo_acesso(p_vendedor_id uuid)
returns jsonb
language plpgsql volatile security definer
set search_path = public, extensions
as $$
declare
  v public.vendedores := public._exigir_codigo_permitido(p_vendedor_id);
  v_letras constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; -- sem 0/O e 1/I
  v_bytes bytea := extensions.gen_random_bytes(8);
  v_codigo text := '';
  v_expira timestamptz := now() + interval '24 hours';
begin
  if not v.ativo then raise exception 'Ative o usuário antes de gerar o código.'; end if;
  for i in 0..7 loop
    v_codigo := v_codigo || substr(v_letras, (get_byte(v_bytes, i) % 32) + 1, 1);
  end loop;
  delete from public.codigos_acesso where vendedor_id = v.id and usado_em is null;
  insert into public.codigos_acesso (vendedor_id, codigo_hash, criado_por, expira_em)
  values (v.id, encode(extensions.digest(v_codigo, 'sha256'), 'hex'), public._nome_logado(), v_expira);
  return jsonb_build_object('codigo', left(v_codigo, 4) || '-' || right(v_codigo, 4), 'expira_em', v_expira);
end;
$$;

-- Desconecta todos os aparelhos que entraram por código (e cancela o código ainda não usado).
create or replace function public.revogar_acessos_codigo(p_vendedor_id uuid)
returns int
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_qtd int;
begin
  perform public._exigir_codigo_permitido(p_vendedor_id);
  delete from public.codigos_acesso where vendedor_id = p_vendedor_id and usado_em is null;
  delete from public.acessos_codigo where vendedor_id = p_vendedor_id;
  get diagnostics v_qtd = row_count;
  return v_qtd;
end;
$$;

-- A pessoa (numa sessão anônima) digita o código e fica ligada ao cadastro.
-- Erros de código voltam como {ok: false} (não como exceção) para a tentativa ficar registrada.
create or replace function public.resgatar_codigo_acesso(p_codigo text)
returns jsonb
language plpgsql volatile security definer
set search_path = public, extensions
as $$
declare
  v_codigo text := upper(regexp_replace(coalesce(p_codigo, ''), '[^A-Za-z0-9]', '', 'g'));
  c public.codigos_acesso;
  v public.vendedores;
begin
  if auth.uid() is null then raise exception 'Sessão não encontrada. Atualize a página.'; end if;
  if exists (select 1 from auth.identities where user_id = auth.uid() and provider = 'discord') then
    raise exception 'Você já entrou com o Discord. O código é só para quem não consegue entrar pelo Discord.';
  end if;
  delete from public.codigo_tentativas where criado_em < now() - interval '1 day';
  if (select count(*) from public.codigo_tentativas
       where user_id = auth.uid() and criado_em > now() - interval '15 minutes') >= 5 then
    return jsonb_build_object('ok', false, 'erro', 'Muitas tentativas erradas. Espere 15 minutos e tente de novo.');
  end if;
  select * into c from public.codigos_acesso
   where codigo_hash = encode(extensions.digest(v_codigo, 'sha256'), 'hex')
     and usado_em is null and expira_em > now()
   for update;
  if c.id is null then
    insert into public.codigo_tentativas (user_id) values (auth.uid());
    return jsonb_build_object('ok', false, 'erro', 'Código inválido, já usado ou vencido. Peça um novo código à liderança.');
  end if;
  select * into v from public.vendedores where id = c.vendedor_id;
  if not coalesce(v.ativo, false) then
    return jsonb_build_object('ok', false, 'erro', 'Este cadastro está desativado. Fale com a liderança.');
  end if;
  update public.codigos_acesso set usado_em = now() where id = c.id;
  insert into public.acessos_codigo (user_id, vendedor_id) values (auth.uid(), v.id)
  on conflict (user_id) do update set vendedor_id = excluded.vendedor_id, criado_em = now();
  return jsonb_build_object('ok', true, 'nome', coalesce(v.nome_discord, v.nome));
end;
$$;

-- Cancelar venda: exige justificativa, guarda quem cancelou e quando.
create or replace function public.cancelar_venda(p_id uuid, p_motivo text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_motivo text := btrim(coalesce(p_motivo, ''));
  v public.vendas;
  v_ini date;
  pg public.pagamentos;
begin
  if not public.tem_permissao('cancelar_venda') then raise exception 'Você não tem permissão para cancelar vendas.'; end if;
  if length(v_motivo) < 3 then raise exception 'Informe a justificativa do cancelamento.'; end if;
  if length(v_motivo) > 300 then raise exception 'A justificativa pode ter no máximo 300 caracteres.'; end if;

  -- Comissão já paga: a venda entrou no valor pago e não pode mais ser cancelada.
  select * into v from public.vendas where id = p_id;
  if v.id is not null and not v.cancelada then
    v_ini := public._inicio_semana((v.criado_em at time zone 'America/Sao_Paulo')::date);
    -- mesma trava do registrar_pagamento: não deixa pagar e cancelar ao mesmo tempo
    perform pg_advisory_xact_lock(hashtext('pagamento:' || v.vendedor_id::text || ':' || v_ini::text));
    select * into pg from public.pagamentos
    where vendedor_id = v.vendedor_id and semana_inicio = v_ini order by pago_em desc limit 1;
    if pg.id is not null then
      raise exception 'Não é possível cancelar a venda #%: a comissão de % da semana de % a % já foi paga em % por %. O valor pago já inclui esta venda.',
        v.numero, v.vendedor_nome, to_char(v_ini, 'DD/MM'), to_char(v_ini + 6, 'DD/MM/YYYY'),
        to_char(pg.pago_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY "às" HH24:MI'), coalesce(pg.pago_por_nome, 'um administrador');
    end if;
  end if;

  update public.vendas set cancelada = true, cancelada_em = now(), cancelada_motivo = v_motivo, cancelada_por = public._nome_logado()
  where id = p_id and not cancelada;
  if not found then raise exception 'Venda não encontrada ou já cancelada.'; end if;
end;
$$;

-- Reativar não é permitido: a venda voltaria a contar numa semana que já pode estar fechada
-- (relatório enviado, comissão paga). O caminho é refazer a venda na semana atual.
create or replace function public.reativar_venda(p_id uuid)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
begin
  raise exception 'Uma venda cancelada não pode ser reativada: ela voltaria a contar na semana em que foi feita, que pode já ter relatório enviado e comissão paga. Use "Refazer na semana atual" para registrar a mesma venda de novo.';
end;
$$;

-- Registra de novo uma venda cancelada na data de hoje: mesmos itens, quantidades, cliente e vendedor,
-- com os preços, a comissão e o craft atuais da tabela (como uma venda nova).
create or replace function public.refazer_venda(p_id uuid)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v public.vendas;
  v_id uuid;
  v_numero bigint;
  v_pct numeric := coalesce((select percentual_comissao from public.configuracoes where id = 1), 0.15);
  v_taxa_membro numeric := coalesce((select percentual_membro from public.configuracoes where id = 1), 0);
  v_parceria public.parcerias;
  v_fora text;
  v_total numeric(16, 2);
  v_comissao numeric(16, 2);
begin
  if not public.tem_permissao('cancelar_venda') then raise exception 'Você não tem permissão para refazer vendas.'; end if;
  select * into v from public.vendas where id = p_id for update;
  if v.id is null then raise exception 'Venda não encontrada.'; end if;
  if not v.cancelada then raise exception 'Só uma venda cancelada pode ser refeita.'; end if;
  if v.refeita_como is not null or v.refeita_como_numero is not null then
    raise exception 'A venda #% já foi refeita como venda #%.', v.numero, v.refeita_como_numero;
  end if;

  -- Tudo precisa continuar disponível, como numa venda nova.
  if v.com_parceria then
    select * into v_parceria from public.parcerias where id = v.parceria_id and ativo;
    if v_parceria.id is null then
      raise exception 'Não dá para refazer: a parceria % não está mais ativa.', coalesce(v.parceria_nome, '');
    end if;
  end if;
  select string_agg(i.produto_nome, ', ' order by i.produto_nome) into v_fora
  from public.venda_itens i left join public.produtos p on p.id = i.produto_id and p.ativo
  where i.venda_id = v.id and p.id is null;
  if v_fora is not null then
    raise exception 'Não dá para refazer: % não está(ão) mais à venda na calculadora.', v_fora;
  end if;

  insert into public.vendas (vendedor_id, vendedor_nome, parceria_id, parceria_nome, com_parceria, membro, cliente, total, comissao, observacao, refeita_de_numero)
  values (v.vendedor_id, v.vendedor_nome, v.parceria_id, coalesce(v_parceria.nome, v.parceria_nome), v.com_parceria, v.membro,
          case when v.com_parceria then v_parceria.nome else v.cliente end, 0, 0,
          left(concat_ws(' · ', 'Refeita da venda #' || v.numero || ' por ' || public._nome_logado() || ' (preços atuais)', v.observacao), 300), v.numero)
  returning id, numero into v_id, v_numero;

  insert into public.venda_itens (venda_id, produto_id, produto_nome, icone, quantidade, preco_unitario, subtotal, comissao, craft,
                                  valor_bruto, taxa_maquina, taxa_secagem, taxa_cliente, valor_maquina, valor_secagem, valor_cliente)
  -- comissão: percentual sobre o valor vendido (como no registrar_venda); venda para membro não tem comissão.
  -- Serviço: o percentual da lavagem é o da venda original (o das máquinas que lavaram).
  select v_id, p.id, p.nome, p.icone, i.quantidade, x.preco, case when p.servico then s.valor_organizacao else i.quantidade * x.preco end,
         round(case when p.servico then s.valor_organizacao else i.quantidade * x.preco end * case when v.membro then 0 else v_pct end),
         public._craft_total(p.craft, i.quantidade),
         case when p.servico then i.quantidade * (case when v.com_parceria and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end) end,
         case when p.servico then coalesce(i.taxa_maquina, p.taxa_maquina) end, p.taxa_secagem,
         case when p.servico then (case when v.membro then greatest(v_taxa_membro, public._taxa_custo(i.quantidade * p.preco_sem_parceria, s.valor_maquina, s.valor_secagem))
                                        when v.com_parceria and p.permite_parceria then p.taxa_parceria else p.taxa_pista end) end,
         s.valor_maquina, s.valor_secagem, s.valor_cliente
  from public.venda_itens i
  join public.produtos p on p.id = i.produto_id
  left join lateral public._calculo_servico(i.quantidade * (case when v.com_parceria and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end),
                                            coalesce(i.taxa_maquina, p.taxa_maquina), p.taxa_secagem,
                                            case when v.membro then v_taxa_membro when v.com_parceria and p.permite_parceria then p.taxa_parceria else p.taxa_pista end, v.membro) s on p.servico
  cross join lateral (select case when p.servico then round(s.valor_organizacao / i.quantidade, 2)
                                  when v.com_parceria and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end as preco) x
  where i.venda_id = v.id
  order by p.nome;

  select coalesce(sum(subtotal), 0), coalesce(sum(comissao), 0) into v_total, v_comissao from public.venda_itens where venda_id = v_id;
  update public.vendas set total = v_total, comissao = v_comissao where id = v_id;

  update public.vendas set refeita_como = v_id, refeita_como_numero = v_numero where id = v.id;
  perform public._notificar_venda(v_id);
  return jsonb_build_object('id', v_id, 'numero', v_numero, 'total', v_total, 'total_antes', v.total);
end;
$$;

-- -----------------------------------------------------------------------------
-- Parcerias: histórico, encerramento com motivo e perfil
-- -----------------------------------------------------------------------------

-- Nome de quem está logado (para o histórico).
create or replace function public._nome_logado()
returns text
language sql stable security definer
set search_path = public
as $$
  select coalesce((select coalesce(v.nome_discord, v.nome) from public.vendedores v
                   where v.discord_id = public._discord_id() limit 1), 'Administrador');
$$;

-- Valida o cadastro e registra criação/edição no histórico.
create or replace function public._parceria_antes()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  v_prod text;
  v_padrao text;
  v_lista text[];
begin
  new.nome := btrim(new.nome);
  new.responsavel := nullif(btrim(coalesce(new.responsavel, '')), '');
  new.observacoes := nullif(btrim(coalesce(new.observacoes, '')), '');
  new.localizacao := nullif(btrim(coalesce(new.localizacao, '')), '');
  if length(coalesce(new.observacoes, '')) > 500 then
    raise exception 'As observações podem ter no máximo 500 caracteres.';
  end if;
  -- Imagens: só caminhos dentro da pasta da própria parceria no bucket.
  if (new.img_localizacao is not null and new.img_localizacao !~ ('^' || new.id::text || '/[a-z0-9_.-]{1,80}$'))
     or (new.img_banner is not null and new.img_banner !~ ('^' || new.id::text || '/[a-z0-9_.-]{1,80}$'))
     or (new.img_cores is not null and new.img_cores !~ ('^' || new.id::text || '/[a-z0-9_.-]{1,80}$')) then
    raise exception 'Imagem inválida.';
  end if;
  -- Produtos da organização: limpa espaços, tira repetidos e usa a mesma grafia
  -- de outra parceria quando o produto já existe (ignorando maiúsculas).
  v_lista := '{}';
  foreach v_prod in array coalesce(new.produtos, '{}') loop
    v_prod := regexp_replace(btrim(coalesce(v_prod, '')), '\s+', ' ', 'g');
    continue when v_prod = '';
    if length(v_prod) > 40 then raise exception 'Nome de produto muito longo (máximo 40 caracteres).'; end if;
    v_padrao := null;
    select e into v_padrao from public.parcerias p2, unnest(p2.produtos) e
    where p2.id <> new.id and lower(e) = lower(v_prod) limit 1;
    v_prod := coalesce(v_padrao, v_prod);
    if not exists (select 1 from unnest(v_lista) x where lower(x) = lower(v_prod)) then
      v_lista := v_lista || v_prod;
    end if;
  end loop;
  if coalesce(array_length(v_lista, 1), 0) > 20 then raise exception 'Informe no máximo 20 produtos.'; end if;
  new.produtos := v_lista;
  if new.feita_por_id is not null then
    select coalesce(nome_discord, nome) into new.feita_por_nome from public.vendedores where id = new.feita_por_id;
  end if;
  return new;
end;
$$;

create or replace function public._parceria_depois()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  v_mudou text[] := '{}';
begin
  perform set_config('bd.ref', 'parceria:' || new.id::text, true);
  if tg_op = 'INSERT' then
    insert into public.parceria_historico (parceria_id, tipo, descricao, autor)
    values (new.id, 'criada', 'Parceria cadastrada' || coalesce(' por ' || new.feita_por_nome, '') || '.', public._nome_logado());
    if new.ativo then
      perform public._novidade('parceria', 'Nova parceria: ' || new.nome,
        case when cardinality(new.produtos) > 0 then 'Vende: ' || array_to_string(new.produtos, ', ') end);
    end if;
    return new;
  end if;
  if new.ativo is distinct from old.ativo then
    perform public._novidade('parceria', case when new.ativo then 'Parceria reativada: ' else 'Parceria encerrada: ' end || new.nome,
      case when not new.ativo and new.encerrada_motivo is not null then 'Motivo: ' || new.encerrada_motivo end);
  end if;
  if new.nome is distinct from old.nome then v_mudou := v_mudou || ('nome: ' || old.nome || ' → ' || new.nome); end if;
  if new.responsavel is distinct from old.responsavel then v_mudou := v_mudou || 'responsável'::text; end if;
  if new.observacoes is distinct from old.observacoes then v_mudou := v_mudou || 'observações'::text; end if;
  if new.produtos is distinct from old.produtos then v_mudou := v_mudou || 'produtos'::text; end if;
  if new.localizacao is distinct from old.localizacao then v_mudou := v_mudou || 'localização'::text; end if;
  if new.img_localizacao is distinct from old.img_localizacao then v_mudou := v_mudou || 'imagem da localização'::text; end if;
  if new.img_banner is distinct from old.img_banner then v_mudou := v_mudou || 'tabela de preços'::text; end if;
  if new.img_cores is distinct from old.img_cores then v_mudou := v_mudou || 'cores da organização'::text; end if;
  if new.feita_por_id is distinct from old.feita_por_id then v_mudou := v_mudou || ('feita por: ' || coalesce(new.feita_por_nome, '—')); end if;
  if array_length(v_mudou, 1) > 0 then
    insert into public.parceria_historico (parceria_id, tipo, descricao, autor)
    values (new.id, 'editada', 'Alterado: ' || array_to_string(v_mudou, ', ') || '.', public._nome_logado());
    if new.ativo and old.ativo then
      perform public._novidade('parceria', 'Parceria atualizada: ' || new.nome,
        concat_ws(' · ', 'Alterado: ' || array_to_string(v_mudou, ', ') || '.',
          case when new.produtos is distinct from old.produtos then 'Vende: ' || coalesce(nullif(array_to_string(new.produtos, ', '), ''), '—') end));
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists parceria_antes on public.parcerias;
create trigger parceria_antes before insert or update on public.parcerias
  for each row execute function public._parceria_antes();
drop trigger if exists parceria_depois on public.parcerias;
create trigger parceria_depois after insert or update on public.parcerias
  for each row execute function public._parceria_depois();

-- Encerrar exige um motivo, que fica no cadastro e no histórico.
create or replace function public.encerrar_parceria(p_id uuid, p_motivo text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_motivo text := btrim(coalesce(p_motivo, ''));
  v_quem text := public._nome_logado();
begin
  if not public.tem_permissao('encerrar_parceria') then raise exception 'Você não tem permissão para encerrar parcerias.'; end if;
  if length(v_motivo) < 3 then raise exception 'Informe o motivo do encerramento.'; end if;
  if length(v_motivo) > 500 then raise exception 'O motivo pode ter no máximo 500 caracteres.'; end if;
  update public.parcerias set ativo = false, encerrada_em = now(), encerrada_motivo = v_motivo, encerrada_por = v_quem
  where id = p_id and ativo;
  if not found then raise exception 'Parceria não encontrada ou já encerrada.'; end if;
  insert into public.parceria_historico (parceria_id, tipo, descricao, autor)
  values (p_id, 'encerrada', 'Motivo: ' || v_motivo, v_quem);
end;
$$;

create or replace function public.reativar_parceria(p_id uuid)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
begin
  if not public.tem_permissao('encerrar_parceria') then raise exception 'Você não tem permissão para reativar parcerias.'; end if;
  update public.parcerias set ativo = true, encerrada_em = null, encerrada_motivo = null, encerrada_por = null
  where id = p_id and not ativo;
  if not found then raise exception 'Parceria não encontrada ou já ativa.'; end if;
  insert into public.parceria_historico (parceria_id, tipo, descricao, autor)
  values (p_id, 'reativada', 'Parceria reativada.', public._nome_logado());
end;
$$;

-- Tudo para a tela de perfil: números de vendas, últimas vendas, produtos e histórico.
create or replace function public.perfil_parceria(p_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  r jsonb;
begin
  if not public.tem_permissao('ver_parcerias') then raise exception 'Acesso negado.'; end if;
  if not exists (select 1 from public.parcerias where id = p_id) then raise exception 'Parceria não encontrada.'; end if;
  select jsonb_build_object(
    'total', coalesce(sum(v.total), 0),
    'quantidade', count(*),
    'primeira_venda', min(v.criado_em),
    'ultima_venda', max(v.criado_em)
  ) into r
  from public.vendas v where v.parceria_id = p_id and not v.cancelada;

  r := r || jsonb_build_object(
    'por_produto', coalesce((
      select jsonb_agg(x order by x.total desc) from (
        select i.produto_nome as nome, max(i.icone) as icone, max(pr.imagem) as imagem,
               sum(i.quantidade) as quantidade, sum(i.subtotal) as total
        from public.venda_itens i join public.vendas v on v.id = i.venda_id
        left join public.produtos pr on pr.id = i.produto_id
        where v.parceria_id = p_id and not v.cancelada
        group by i.produto_nome) x), '[]'::jsonb),
    'vendas', coalesce((
      select jsonb_agg(x order by x.criado_em desc) from (
        select v.numero, v.criado_em, v.vendedor_nome, v.total, v.cancelada,
               (select string_agg(i.produto_nome || ' x' || i.quantidade, ', ' order by i.id) from public.venda_itens i where i.venda_id = v.id) as itens
        from public.vendas v where v.parceria_id = p_id
        order by v.criado_em desc limit 30) x), '[]'::jsonb),
    'historico', coalesce((
      select jsonb_agg(jsonb_build_object('tipo', h.tipo, 'descricao', h.descricao, 'autor', h.autor, 'criado_em', h.criado_em) order by h.criado_em desc, h.id desc)
      from public.parceria_historico h where h.parceria_id = p_id), '[]'::jsonb)
  );
  return r;
end;
$$;

-- Previsão da semana seguinte ao período (p_fim + 1 a p_fim + 7), pelo histórico de vendas: média ponderada das até 4
-- semanas que terminam no período (a mais recente pesa 4, depois 3, 2 e 1; semanas antes da primeira venda não contam).
-- A semana em andamento entra projetada para 7 dias (vendas até agora × 7 ÷ dias passados, no mínimo 1 dia), com peso
-- proporcional ao que já passou dela. Quantidade de cada produto arredondada para cima; materiais pelo craft atual do
-- cadastro (com o "a cada" de cada material). Produtos inativos ou excluídos ficam de fora.
create or replace function public._previsao(p_fim date)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  with primeira as (select min(criado_em) as em from public.vendas where not cancelada),
  semanas as (
    select k, 5 - k as peso_base,
           (((p_fim + 1) - 7 * k)::timestamp at time zone 'America/Sao_Paulo') as ini,
           (((p_fim + 1) - 7 * (k - 1))::timestamp at time zone 'America/Sao_Paulo') as fim
    from generate_series(1, 4) k
  ),
  validas as (
    select s.k, s.ini, s.fim,
           s.peso_base * least(1, extract(epoch from now() - s.ini) / (7 * 86400)) as peso,
           case when s.fim > now() then 7 / greatest(extract(epoch from now() - s.ini) / 86400, 1) else 1 end as fator
    from semanas s, primeira p
    where p.em is not null and s.fim > p.em and s.ini < now()
  ),
  pesos as (select coalesce(sum(peso), 0) as total, count(*) as semanas from validas),
  itens as (
    select i.produto_id, s.peso, sum(i.quantidade) * s.fator as qtd, sum(i.subtotal) * s.fator as total,
           sum(coalesce(i.valor_bruto, 0)) * s.fator as bruto
    from validas s
    join public.vendas v on not v.cancelada and v.criado_em >= s.ini and v.criado_em < s.fim
    join public.venda_itens i on i.venda_id = v.id
    where i.produto_id is not null
    group by i.produto_id, s.k, s.peso, s.fator
  ),
  prev as (
    select it.produto_id, sum(it.peso * it.qtd) / pw.total as qtd, sum(it.peso * it.total) / pw.total as total,
           sum(it.peso * it.bruto) / pw.total as bruto
    from itens it, pesos pw where pw.total > 0
    group by it.produto_id, pw.total
  ),
  p2 as (
    select pr.id, pr.nome, pr.icone, pr.imagem, pr.servico, pr.ordem, coalesce(pr.craft, '[]'::jsonb) as craft_un,
           ceil(pv.qtd)::bigint as quantidade, round(pv.total) as total, round(pv.bruto) as bruto
    from prev pv join public.produtos pr on pr.id = pv.produto_id and pr.ativo
    where pv.qtd > 0
  ),
  mat as (
    select e->>'material' as nome, (e->>'quantidade')::numeric as q
    from p2, jsonb_array_elements(public._craft_total(p2.craft_un, p2.quantidade)) e
  )
  select jsonb_build_object(
    'inicio', p_fim + 1,
    'fim', p_fim + 7,
    'semanas', (select semanas from pesos),
    'total', (select coalesce(sum(total), 0) from p2),
    'produtos', coalesce((select jsonb_agg(jsonb_build_object('nome', nome, 'icone', icone, 'imagem', imagem, 'servico', servico,
                                                              'quantidade', quantidade, 'total', total, 'bruto', bruto)
                                           order by servico desc, total desc, ordem, nome) from p2), '[]'::jsonb),
    'craft', coalesce((select jsonb_agg(jsonb_build_object('nome', nome, 'quantidade', q) order by nome)
                       from (select nome, sum(q) as q from mat where q > 0 group by nome) x), '[]'::jsonb));
$$;

-- Relatório de um período (por padrão, a semana de segunda a domingo).
-- Bônus das metas de P1 entre p_ini e p_fim, por quem recebe (o P1 informado, ou quem registrou nas entradas antigas).
-- A meta (configuracoes.meta_p1) é em dinheiro sujo e vale para a soma da semana inteira de cada P1: se não atingir, a parte é 0.
-- O bônus de cada entrada pode ser negativo (custo maior que o dinheiro limpo) e desconta das outras; na semana, nunca menos que 0.
drop function if exists public._metas_p1_partes(timestamptz, timestamptz); -- as colunas mudaram
create or replace function public._metas_p1_partes(p_ini timestamptz, p_fim timestamptz)
returns table (meta_id uuid, chave text, vendedor_id uuid, discord_id text, nome text, valor numeric, bonus numeric,
               semana date, total_semana numeric, atingiu boolean, parte numeric, limpo numeric)
language sql stable security definer
set search_path = public
as $$
  with semanas as (
    -- semanas inteiras que tocam o período, para somar a meta mesmo que o período comece no meio da semana
    select (public._inicio_semana((p_ini at time zone 'America/Sao_Paulo')::date)::timestamp at time zone 'America/Sao_Paulo') as ini,
           ((public._inicio_semana(((p_fim - interval '1 second') at time zone 'America/Sao_Paulo')::date) + 7)::timestamp at time zone 'America/Sao_Paulo') as fim
  ),
  x as (
    select m.id, m.criado_em, m.valor, m.bonus, round(m.valor * (100 - m.percentual_lavagem) / 100) as limpo, p.chave, p.vendedor_id, p.discord_id, p.nome,
           public._inicio_semana((m.criado_em at time zone 'America/Sao_Paulo')::date) as semana
    from public.metas_p1 m, semanas
    cross join lateral public._acao_partes(
      case when m.p1_nome is null then m.vendedor_id end, case when m.p1_nome is null then m.vendedor_nome end,
      case when m.p1_nome is null then '[]'::jsonb else jsonb_build_array(jsonb_build_object('id', m.p1_discord_id, 'nome', m.p1_nome)) end,
      m.bonus) p
    where not m.cancelada and m.criado_em >= semanas.ini and m.criado_em < semanas.fim
  ),
  t as (
    select x.*, sum(x.valor) over (partition by x.chave, x.semana) as total_semana, sum(x.bonus) over (partition by x.chave, x.semana) as bonus_semana from x
  )
  select t.id, t.chave, t.vendedor_id, t.discord_id, t.nome, t.valor, t.bonus, t.semana, t.total_semana,
         t.total_semana >= coalesce((select meta_p1 from public.configuracoes where id = 1), 0),
         case when t.total_semana >= coalesce((select meta_p1 from public.configuracoes where id = 1), 0) and t.bonus_semana > 0 then t.bonus else 0 end,
         t.limpo
  from t
  where t.criado_em >= p_ini and t.criado_em < p_fim;
$$;
revoke execute on function public._metas_p1_partes(timestamptz, timestamptz) from public, anon, authenticated;

-- Retiradas de P1 entre p_ini e p_fim, com a mesma chave de pessoa das metas (cadastro, id do Discord ou nome).
create or replace function public._p1_retiradas_de(p_ini timestamptz, p_fim timestamptz)
returns table (chave text, discord_id text, nome text, valor numeric, semana date)
language sql stable security definer
set search_path = public
as $$
  select p.chave, p.discord_id, p.nome, x.valor,
         public._inicio_semana((x.criado_em at time zone 'America/Sao_Paulo')::date)
  from public.p1_retiradas x
  cross join lateral public._acao_partes(null, null, jsonb_build_array(jsonb_build_object('id', x.p1_discord_id, 'nome', x.p1_nome)), 0) p
  where not x.cancelada and x.criado_em >= p_ini and x.criado_em < p_fim;
$$;
revoke execute on function public._p1_retiradas_de(timestamptz, timestamptz) from public, anon, authenticated;

-- Conta de itens dos P1 até p_fim: o que cada um retirou da facção menos o que declarou como usado ou perdido nas entradas.
-- retirados, usados e perdidos são os do período; saldo é o que está com o P1 (sem prestação de contas) em p_fim, mesmo que
-- tenha sido retirado em semanas anteriores, pelo preço médio das retiradas.
create or replace function public._p1_itens_resumo(p_ini timestamptz, p_fim timestamptz)
returns table (chave text, discord_id text, nome text, item text, item_nome text, retirados numeric, usados numeric, perdidos numeric,
               saldo numeric, valor_saldo numeric)
language sql stable security definer
set search_path = public
as $$
  with mov as (
    select x.criado_em, x.p1_discord_id as did, x.p1_nome as p1, e->>'id' as item, e->>'nome' as item_nome,
           (e->>'quantidade')::numeric as ret, 0::numeric as uso, 0::numeric as per, (e->>'quantidade')::numeric * (e->>'preco')::numeric as valor
    from public.p1_retiradas x cross join lateral jsonb_array_elements(x.itens) e
    where not x.cancelada and x.criado_em < p_fim
    union all
    select m.criado_em, m.p1_discord_id, m.p1_nome, e->>'id', e->>'nome', 0, (e->>'usados')::numeric, (e->>'perdidos')::numeric, 0
    from public.metas_p1 m cross join lateral jsonb_array_elements(m.itens) e
    where not m.cancelada and m.p1_nome is not null and m.criado_em < p_fim
  ),
  c as (
    select p.chave, max(p.discord_id) as discord_id, max(p.nome) as nome, mov.item, max(mov.item_nome) as item_nome,
           coalesce(sum(ret) filter (where criado_em >= p_ini), 0) as retirados, coalesce(sum(uso) filter (where criado_em >= p_ini), 0) as usados,
           coalesce(sum(per) filter (where criado_em >= p_ini), 0) as perdidos, sum(ret - uso - per) as saldo,
           sum(valor) / nullif(sum(ret), 0) as medio
    from mov cross join lateral public._acao_partes(null, null, jsonb_build_array(jsonb_build_object('id', mov.did, 'nome', mov.p1)), 0) p
    group by p.chave, mov.item
  )
  select c.chave, c.discord_id, c.nome, c.item, coalesce(i.nome, c.item_nome), c.retirados, c.usados, c.perdidos, c.saldo,
         round(greatest(c.saldo, 0) * coalesce(c.medio, 0))
  from c left join public.p1_itens i on i.id::text = c.item
  where c.saldo <> 0 or c.retirados > 0 or c.usados > 0 or c.perdidos > 0;
$$;
revoke execute on function public._p1_itens_resumo(timestamptz, timestamptz) from public, anon, authenticated;

-- A mesma conta, uma linha por P1, com os itens em lista.
create or replace function public._p1_itens_pessoas(p_ini timestamptz, p_fim timestamptz)
returns table (chave text, discord_id text, nome text, itens jsonb, valor_saldo numeric)
language sql stable security definer
set search_path = public
as $$
  select x.chave, max(x.discord_id), max(x.nome),
         jsonb_agg(jsonb_build_object('id', x.item, 'nome', x.item_nome, 'retirados', x.retirados, 'usados', x.usados, 'perdidos', x.perdidos,
                                      'saldo', x.saldo, 'valor', x.valor_saldo) order by x.item_nome),
         sum(x.valor_saldo)
  from public._p1_itens_resumo(p_ini, p_fim) x group by x.chave;
$$;
revoke execute on function public._p1_itens_pessoas(timestamptz, timestamptz) from public, anon, authenticated;

-- Bônus das ações entre p_ini e p_fim, por pessoa (responsável e participantes). A meta (configuracoes.meta_acao) vale
-- para a soma do dinheiro das ações de que a pessoa participou na semana inteira: se não atingir, a parte é 0.
create or replace function public._acoes_partes(p_ini timestamptz, p_fim timestamptz)
returns table (acao_id uuid, chave text, vendedor_id uuid, discord_id text, nome text, valor numeric, bonus numeric,
               semana date, total_semana numeric, atingiu boolean, parte numeric, responsavel boolean)
language sql stable security definer
set search_path = public
as $$
  with semanas as (
    select (public._inicio_semana((p_ini at time zone 'America/Sao_Paulo')::date)::timestamp at time zone 'America/Sao_Paulo') as ini,
           ((public._inicio_semana(((p_fim - interval '1 second') at time zone 'America/Sao_Paulo')::date) + 7)::timestamp at time zone 'America/Sao_Paulo') as fim
  ),
  x as (
    select a.id, a.criado_em, a.valor, a.bonus, p.chave, p.vendedor_id, p.discord_id, p.nome, p.parte, p.responsavel,
           public._inicio_semana((a.criado_em at time zone 'America/Sao_Paulo')::date) as semana
    from public.acoes a, semanas
    cross join lateral public._acao_partes_de(a) p
    where not a.cancelada and a.criado_em >= semanas.ini and a.criado_em < semanas.fim
  ),
  t as (
    select x.*, sum(x.valor) over (partition by x.chave, x.semana) as total_semana from x
  )
  select t.id, t.chave, t.vendedor_id, t.discord_id, t.nome, t.valor, t.bonus, t.semana, t.total_semana,
         t.total_semana >= coalesce((select meta_acao from public.configuracoes where id = 1), 0),
         case when t.total_semana >= coalesce((select meta_acao from public.configuracoes where id = 1), 0) then t.parte else 0 end,
         t.responsavel
  from t
  where t.criado_em >= p_ini and t.criado_em < p_fim;
$$;
revoke execute on function public._acoes_partes(timestamptz, timestamptz) from public, anon, authenticated;

create or replace function public._relatorio(p_inicio date, p_fim date)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  with periodo as (
    select (p_inicio::timestamp at time zone 'America/Sao_Paulo') as ini,
           ((p_fim + 1)::timestamp at time zone 'America/Sao_Paulo') as fim
  ),
  v as (
    select ve.* from public.vendas ve, periodo
    where not ve.cancelada and ve.criado_em >= periodo.ini and ve.criado_em < periodo.fim
  ),
  -- ações e metas de P1 do período (o bônus é pago a quem registrou)
  a as (
    select x.* from public.acoes x, periodo
    where not x.cancelada and x.criado_em >= periodo.ini and x.criado_em < periodo.fim
  ),
  mp as (
    select x.* from public.metas_p1 x, periodo
    where not x.cancelada and x.criado_em >= periodo.ini and x.criado_em < periodo.fim
  ),
  -- quem recebe o bônus de cada meta de P1: o P1 informado (ou quem registrou, nas entradas antigas)
  -- (o bônus só conta se o P1 atingiu a meta semanal)
  mpp as (
    select p.* from periodo cross join lateral public._metas_p1_partes(periodo.ini, periodo.fim) p
  ),
  -- produtos da facção que cada P1 pegou: são o custo das metas de P1 (lucro = dinheiro já limpo - custo; o bônus é à parte)
  rp as (
    select x.* from periodo cross join lateral public._p1_retiradas_de(periodo.ini, periodo.fim) x
  ),
  ip as (
    select x.* from periodo cross join lateral public._p1_itens_pessoas(periodo.ini, periodo.fim) x
  ),
  -- partes do bônus de cada ação (dividido igualmente entre o responsável e os participantes; só conta para quem
  -- atingiu a meta semanal de ações)
  ap as (
    select p.* from periodo cross join lateral public._acoes_partes(periodo.ini, periodo.fim) p
  ),
  -- materiais usados em cada item vendido
  ic as (
    select i.produto_nome, m.material, m.quantidade
    from public.venda_itens i join v on v.id = i.venda_id
    cross join lateral (
      select e->>'material' as material, (e->>'quantidade')::numeric as quantidade from jsonb_array_elements(i.craft) e
      union all select 'Placa', i.craft_placa where i.craft_placa > 0
      union all select coalesce(i.material_nome, 'Material'), i.craft_material where i.craft_material > 0
    ) m
  )
  select jsonb_build_object(
    'inicio', p_inicio,
    'fim', p_fim,
    'quantidade', (select count(*) from v),
    'total', (select coalesce(sum(total), 0) from v),
    'total_com_parceria', (select coalesce(sum(total), 0) from v where com_parceria),
    'total_sem_parceria', (select coalesce(sum(total), 0) from v where not com_parceria),
    'comissao', (select coalesce(sum(comissao), 0) from v),
    'percentual_comissao', (select percentual_comissao from public.configuracoes where id = 1),
    -- Ações (Elites) e metas de P1: quantidade, dinheiro ganho e bônus; a_pagar = comissões + bônus.
    'acoes', (select jsonb_build_object('quantidade', count(*), 'vitorias', count(*) filter (where vitoria),
                                        'empates', count(*) filter (where empate),
                                        'valor', coalesce(sum(valor), 0), 'bonus_previsto', coalesce(sum(bonus), 0),
                                        'custo', coalesce(sum(custo), 0), 'lucro', coalesce(sum(valor - custo), 0),
                                        'bonus', (select coalesce(sum(parte), 0) from ap)) from a),
    'meta_acao', (select meta_acao from public.configuracoes where id = 1),
    -- quanto cada pessoa somou em ações na semana e se atingiu a meta
    'acao_metas', coalesce((select jsonb_agg(jsonb_build_object('nome', z.nome, 'semana', z.semana, 'quantidade', z.quantidade, 'entregue', z.total_semana,
                                                                'atingiu', z.atingiu, 'bonus', z.parte) order by z.semana, z.total_semana desc)
                            from (select chave, semana, min(nome) nome, max(total_semana) total_semana, bool_or(atingiu) atingiu, sum(parte) parte, count(*) quantidade
                                  from ap group by chave, semana) z), '[]'::jsonb),
    'metas_p1', (select jsonb_build_object('quantidade', count(*), 'valor', coalesce(sum(valor), 0), 'bonus', coalesce(sum(parte), 0),
                                           'bonus_previsto', coalesce(sum(bonus), 0),
                                           'custo', (select coalesce(sum(valor), 0) from rp),
                                           'limpo', coalesce(sum(limpo), 0),
                                           'lucro', coalesce(sum(limpo), 0) - (select coalesce(sum(valor), 0) from rp),
                                           'pendente', (select coalesce(sum(valor_saldo), 0) from ip)) from mpp),
    -- prestação de contas dos itens: por P1, o que retirou, usou e perdeu no período e o que ainda está com ele no fim
    'p1_itens', coalesce((select jsonb_agg(jsonb_build_object('nome', nome, 'itens', itens, 'pendente', valor_saldo) order by valor_saldo desc, nome) from ip), '[]'::jsonb),
    'meta_p1', (select meta_p1 from public.configuracoes where id = 1),
    -- quanto cada P1 entregou na semana, se atingiu a meta e o custo do que pegou (quem só pegou itens também aparece)
    'p1_metas', coalesce((select jsonb_agg(jsonb_build_object('nome', z.nome, 'semana', z.semana, 'quantidade', z.quantidade, 'entregue', z.total_semana,
                                                              'atingiu', z.atingiu, 'bonus', z.parte, 'custo', z.custo, 'limpo', z.limpo, 'lucro', z.limpo - z.custo) order by z.semana, z.total_semana desc, z.custo desc)
                          from (select chave, semana, min(nome) nome, max(total_semana) total_semana, bool_or(atingiu) atingiu, sum(parte) parte,
                                       sum(entradas) quantidade, sum(custo) custo, sum(limpo) limpo
                                from (select chave, semana, nome, total_semana, atingiu, parte, 1 as entradas, 0::numeric as custo, limpo from mpp
                                      union all
                                      select chave, semana, nome, 0, coalesce((select meta_p1 from public.configuracoes where id = 1), 0) <= 0, 0, 0, valor, 0 from rp) u
                                group by chave, semana) z), '[]'::jsonb),
    'percentual_bonus_acao', (select percentual_bonus_acao from public.configuracoes where id = 1),
    'percentual_bonus_p1', (select percentual_bonus_p1 from public.configuracoes where id = 1),
    'a_pagar', (select coalesce(sum(comissao), 0) from v) + (select coalesce(sum(parte), 0) from ap) + (select coalesce(sum(parte), 0) from mpp),
    -- Serviço de lavagem: vendas registradas ao concluir a lavagem (itens com valor bruto).
    'lavagens', (
      select jsonb_build_object('quantidade', count(*), 'bruto', coalesce(sum(i.valor_bruto), 0),
               'custos', coalesce(sum(coalesce(i.valor_maquina, 0) + coalesce(i.valor_secagem, 0)), 0),
               'lavagem', coalesce(sum(i.valor_maquina), 0), 'secagem', coalesce(sum(i.valor_secagem), 0),
               'cliente', coalesce(sum(i.valor_cliente), 0), 'painel', coalesce(sum(i.subtotal), 0),
               'comissao', coalesce(sum(i.comissao), 0))
      from public.venda_itens i join v on v.id = i.venda_id where i.valor_bruto is not null),
    -- Previsão da semana seguinte (vendas esperadas e materiais de craft), pelo histórico.
    'previsao', public._previsao(p_fim),
    -- Pagamento de cada um na semana: comissão das vendas + a parte do bônus das ações em que participou (ou foi o
    -- responsável) + o bônus das metas de P1 que registrou. Participante sem cadastro entra pelo id do Discord.
    'por_vendedor', coalesce((
      select jsonb_agg(x order by x.total desc, x.a_pagar desc) from (
        select s.*, s.comissao + s.bonus_acoes + s.bonus_p1 as a_pagar,
               coalesce(pg.pago, 0) as pago, greatest(s.comissao + s.bonus_acoes + s.bonus_p1 - coalesce(pg.pago, 0), 0) as pendente,
               pg.pago_em, pg.pago_por
        from (
          select g.chave, (array_agg(g.vendedor_id) filter (where g.vendedor_id is not null))[1] as vendedor_id,
                 coalesce(max(vd.nome_discord), max(vd.nome), max(g.nome)) as nome,
                 max(vd.avatar) as avatar, max(vd.id_pagamento) as id_pagamento, coalesce(max(vd.discord_id), max(g.discord_id)) as discord_id,
                 bool_and(g.vendedor_id is null) as sem_cadastro,
                 sum(g.vendas) as quantidade, sum(g.total) as total, sum(g.comissao) as comissao,
                 sum(g.acoes) as acoes, sum(g.bonus_acoes) as bonus_acoes, sum(g.metas) as metas_p1, sum(g.bonus_p1) as bonus_p1
          from (
            select v.vendedor_id::text as chave, v.vendedor_id, null::text as discord_id, v.vendedor_nome as nome, 1 as vendas, v.total, v.comissao,
                   0 as acoes, 0::numeric as bonus_acoes, 0 as metas, 0::numeric as bonus_p1 from v
            union all select ap.chave, ap.vendedor_id, ap.discord_id, ap.nome, 0, 0, 0, 1, ap.parte, 0, 0 from ap
            union all select mpp.chave, mpp.vendedor_id, mpp.discord_id, mpp.nome, 0, 0, 0, 0, 0, 1, mpp.parte from mpp
          ) g left join public.vendedores vd on vd.id = g.vendedor_id
          group by g.chave
        ) s
        left join lateral (
          select sum(p.valor) as pago, max(p.pago_em) as pago_em,
                 (array_agg(p.pago_por_nome order by p.pago_em desc))[1] as pago_por
          from public.pagamentos p
          where p.semana_inicio = public._inicio_semana(p_inicio)
            and (p.chave = s.chave or (s.vendedor_id is not null and p.vendedor_id = s.vendedor_id)
                 or (s.discord_id is not null and p.discord_id = s.discord_id))
        ) pg on true
      ) x), '[]'::jsonb),
    'por_parceria', coalesce((
      select jsonb_agg(x order by x.total desc) from (
        select coalesce(parceria_nome, 'Pista (sem parceria)') as nome, count(*) as quantidade, sum(total) as total
        from v group by coalesce(parceria_nome, 'Pista (sem parceria)')
      ) x), '[]'::jsonb),
    'por_produto', coalesce((
      select jsonb_agg(x order by x.total desc) from (
        select i.produto_nome as nome, max(i.icone) as icone, max(pr.imagem) as imagem,
               sum(i.quantidade) as quantidade, sum(i.subtotal) as total,
               coalesce((select jsonb_agg(jsonb_build_object('nome', c.material, 'quantidade', c.qtd) order by c.material)
                         from (select ic.material, sum(ic.quantidade) as qtd from ic where ic.produto_nome = i.produto_nome
                               group by ic.material) c), '[]'::jsonb) as craft
        from public.venda_itens i join v on v.id = i.venda_id
        left join public.produtos pr on pr.id = i.produto_id
        group by i.produto_nome
      ) x), '[]'::jsonb),
    'craft', coalesce((
      select jsonb_agg(x order by x.nome) from (
        select u.material as nome, sum(u.quantidade) as quantidade
        from (select ic.material, ic.quantidade from ic
              union all -- itens de fabricação própria usados nas ações
              select m->>'material', (m->>'quantidade')::numeric
              from a, jsonb_array_elements(a.itens) i, jsonb_array_elements(coalesce(i->'craft', '[]'::jsonb)) m) u
        group by u.material having sum(u.quantidade) > 0
      ) x), '[]'::jsonb)
  );
$$;

create or replace function public.relatorio_periodo(p_inicio date, p_fim date)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public.tem_permissao('ver_relatorio') then
    raise exception 'Acesso negado.';
  end if;
  return public._relatorio(p_inicio, p_fim);
end;
$$;

-- Opções dos filtros da página Vendas (quem vê vendas pode não acessar o painel).
create or replace function public.vendas_filtros()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public.tem_permissao('ver_vendas') then
    raise exception 'Seu perfil não tem acesso às vendas.';
  end if;
  return jsonb_build_object(
    'vendedores', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'nome', x.nome) order by lower(x.nome))
                            from (select vd.id, coalesce(vd.nome_discord, vd.nome) as nome from public.vendedores vd
                                  where vd.ativo or exists (select 1 from public.vendas v where v.vendedor_id = vd.id)) x), '[]'::jsonb),
    'parcerias', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'nome', p.nome, 'ativo', p.ativo) order by lower(p.nome))
                           from public.parcerias p), '[]'::jsonb));
end;
$$;

-- Total vendido por parceria no período (coluna "Semana" da aba Parcerias).
create or replace function public.vendas_por_parceria(p_inicio date, p_fim date)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public.tem_permissao('ver_parcerias') then
    raise exception 'Acesso negado.';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('parceria_id', parceria_id, 'quantidade', qtd, 'total', total))
    from (select parceria_id, count(*) as qtd, sum(total) as total from public.vendas
          where not cancelada and parceria_id is not null
            and criado_em >= (p_inicio::timestamp at time zone 'America/Sao_Paulo')
            and criado_em < ((p_fim + 1)::timestamp at time zone 'America/Sao_Paulo')
          group by parceria_id) x), '[]'::jsonb);
end;
$$;

drop function if exists public._linhas_relatorio(jsonb, boolean);

-- Peças do visual do relatório no Discord.
create or replace function public._campo(p_nome text, p_valor text, p_inline boolean default true)
returns jsonb
language sql immutable
as $$ select jsonb_build_object('name', left(p_nome, 256), 'value', left(coalesce(nullif(p_valor, ''), '—'), 1024), 'inline', p_inline); $$;

create or replace function public._barra(p_valor numeric, p_max numeric)
returns text
language sql immutable
as $$
  select repeat('▰', n) || repeat('▱', 10 - n)
  from (select least(10, greatest(1, coalesce(round(10 * coalesce(p_valor, 0) / nullif(p_max, 0))::int, 1))) as n) x;
$$;

create or replace function public._medalha(p_pos bigint)
returns text
language sql immutable
as $$ select case p_pos when 1 then '🥇' when 2 then '🥈' when 3 then '🥉' else '`' || p_pos || 'º`' end; $$;

-- Número inteiro com ponto no milhar (para as tabelas do relatório).
create or replace function public._num(p_valor numeric)
returns text
language sql immutable
as $$ select replace(to_char(round(coalesce(p_valor, 0)), 'FM999G999G999G999G990'), ',', '.'); $$;

-- Quantidade de material: inteira com ponto no milhar, ou com até 2 casas decimais (vírgula) quando fracionária.
create or replace function public._qtd(p_valor numeric)
returns text
language sql immutable
as $$
  select case when round(coalesce(p_valor, 0), 2) = trunc(coalesce(p_valor, 0)) then public._num(p_valor)
              else translate(to_char(round(p_valor, 2), 'FM999G999G999G990D99'), ',.', '.,') end;
$$;

-- Uma linha de tabela: textos à esquerda e números à direita, com largura fixa.
create or replace function public._col(p_texto text, p_largura int, p_direita boolean default false)
returns text
language sql immutable
as $$
  select case when p_direita then lpad(left(coalesce(p_texto, ''), p_largura), p_largura)
              else rpad(left(coalesce(p_texto, ''), p_largura), p_largura) end;
$$;

-- Monta a mensagem do relatório: vendas, ações, P1, pagamentos pendentes e previsão, cada um numa seção (embed) própria.
-- r: resultado de _relatorio (+ total_anterior, opcional).
-- Campo de embed com uma tabela em bloco de código (colunas alinhadas no Discord); vazio se não houver linhas.
create or replace function public._campo_tabela(p_nome text, p_linhas text, p_inline boolean default false)
returns jsonb
language sql immutable
as $$
  select case when coalesce(p_linhas, '') = '' then '[]'::jsonb
              else jsonb_build_array(jsonb_build_object('name', p_nome, 'value', '```' || E'\n' || left(p_linhas, 1000) || E'\n' || '```', 'inline', p_inline)) end;
$$;

-- Tabela por pessoa das seções de Ações e de P1: quantidade, valor somado na semana e bônus (até 20 linhas).
-- Com meta definida, a linha termina com ✅ (atingiu) ou ❌ (não atingiu, sem bônus).
create or replace function public._tabela_metas(p_lista jsonb, p_meta numeric)
returns text
language sql immutable
set search_path = public
as $$
  select public._col('Nome', 13) || public._col('Qtd', 4, true) || public._col('Somado', 11, true) || public._col('Bônus', 10, true)
         || E'\n' || string_agg(public._col(e->>'nome', 13) || public._col(e->>'quantidade', 4, true)
              || public._col(public._num((e->>'entregue')::numeric), 11, true)
              || public._col(case when (e->>'atingiu')::boolean then public._num((e->>'bonus')::numeric) else '-' end, 10, true)
              || case when coalesce(p_meta, 0) <= 0 then '' when (e->>'atingiu')::boolean then ' ✅' else ' ❌' end, E'\n' order by ord)
              filter (where ord <= 20)
         || case when count(*) > 20 then E'\n… e mais ' || (count(*) - 20) else '' end
  from jsonb_array_elements(coalesce(p_lista, '[]'::jsonb)) with ordinality t (e, ord);
$$;

-- Descrição das seções de Ações e de P1: período, meta semanal e percentual do bônus.
create or replace function public._descricao_meta(p_ini date, p_fim date, p_meta numeric, p_pct numeric)
returns text
language sql stable
set search_path = public
as $$
  select '**' || to_char(p_ini, 'DD/MM') || ' a ' || to_char(p_fim, 'DD/MM/YYYY') || '**'
    || case when coalesce(p_meta, 0) > 0 then '  ·  meta por pessoa ' || public._formatar_valor(p_meta) else '' end
    || case when coalesce(p_pct, 0) > 0 then '  ·  bônus ' || replace(trim_scale(round(p_pct * 100, 1))::text, '.', ',') || '%' else '' end;
$$;

create or replace function public._corpo_relatorio(r jsonb, p_simulado boolean default false)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v_ini date := (r->>'inicio')::date;
  v_fim date := (r->>'fim')::date;
  v_logo text := public._url_imagem('img/logo.png');
  v_qtd numeric := coalesce((r->>'quantidade')::numeric, 0);
  v_total numeric := coalesce((r->>'total')::numeric, 0);
  v_anterior numeric := (r->>'total_anterior')::numeric;
  v_pct numeric := round(coalesce((r->>'percentual_comissao')::numeric, 0) * 100, 1);
  v_itens numeric;
  v_var text := '';
  v_linhas text;
  v_movim text;   -- itens dos P1: movimento da semana
  v_contas text;  -- P1 com itens sem prestação de contas
  v_campos jsonb;
  v_prev jsonb := '[]'::jsonb;
  v_embeds jsonb;
  v_pendente numeric := 0;
  l jsonb := r->'lavagens';
begin
  select * into c from public.configuracoes where id = 1;
  select coalesce(sum((e->>'quantidade')::numeric), 0) into v_itens from jsonb_array_elements(coalesce(r->'por_produto', '[]')) e;
  if v_anterior is not null and v_anterior > 0 then
    v_var := '  ·  ' || case when v_total >= v_anterior then '📈 +' else '📉 ' end
             || round((v_total - v_anterior) / v_anterior * 100) || '% vs. semana anterior';
  end if;

  -- Resumo em cartões (3 por linha).
  v_campos := jsonb_build_array(
    jsonb_build_object('name', '💰 Total vendido', 'value', '**' || public._formatar_valor(v_total) || '**', 'inline', true),
    jsonb_build_object('name', '🧾 Vendas', 'value', '**' || v_qtd::text || '**', 'inline', true),
    jsonb_build_object('name', '💸 Comissões (' || replace(trim_scale(v_pct)::text, '.', ',') || '%)', 'value', public._formatar_valor((r->>'comissao')::numeric), 'inline', true));

  -- Lavagem: só o que é da organização, do cliente e o custo.
  if coalesce((l->>'quantidade')::int, 0) > 0 then
    v_campos := v_campos || jsonb_build_array(
      jsonb_build_object('name', '🏦 Lavagem · Org', 'value', '**' || public._formatar_valor((l->>'painel')::numeric) || '**', 'inline', true),
      jsonb_build_object('name', '💵 Lavagem · Cliente', 'value', public._formatar_valor((l->>'cliente')::numeric), 'inline', true),
      jsonb_build_object('name', '💸 Lavagem · Custo', 'value', public._formatar_valor((l->>'custos')::numeric), 'inline', true));
  end if;

  if jsonb_array_length(coalesce(r->'por_vendedor', '[]')) > 0 then
    select string_agg(public._col(e->>'nome', 18) || public._col(e->>'quantidade', 4, true)
                      || public._col(public._num((e->>'total')::numeric), 15, true), E'\n' order by ord)
      into v_linhas
      from (select e, row_number() over (order by ord) as ord
            from jsonb_array_elements(r->'por_vendedor') with ordinality t (e, ord)
            where (e->>'quantidade')::int > 0) x where ord <= 10; -- só quem vendeu (ações e P1 têm seção própria)
    v_campos := v_campos || public._campo_tabela('👥 Vendedores', v_linhas);

    select string_agg(public._col(e->>'nome', 22) || public._col(e->>'quantidade', 4, true)
                      || public._col(public._num((e->>'total')::numeric), 11, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(r->'por_parceria') with ordinality t (e, ord) where ord <= 6;
    v_campos := v_campos || public._campo_tabela('🤝 Clientes', v_linhas);

    -- Serviços (lavagem) já têm o bloco próprio acima.
    select string_agg(public._col(e->>'nome', 20) || public._col(public._num((e->>'quantidade')::numeric), 6, true)
                      || public._col(public._num((e->>'total')::numeric), 11, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(r->'por_produto') with ordinality t (e, ord)
      where ord <= 10 and not exists (select 1 from public.produtos p where p.nome = e->>'nome' and p.servico);
    v_campos := v_campos || public._campo_tabela('📦 Produtos', v_linhas);

    select string_agg(public._col(e->>'nome', 25) || public._col(public._qtd((e->>'quantidade')::numeric), 12, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(coalesce(r->'craft', '[]')) with ordinality t (e, ord) where ord <= 10;
    v_campos := v_campos || public._campo_tabela('🧰 Craft usado', v_linhas);
  end if;

  v_embeds := jsonb_build_array(jsonb_build_object(
      'author', jsonb_build_object('name', c.nome_organizacao, 'icon_url', v_logo),
      'title', '📊 Relatório semanal' || case when p_simulado then ' (simulação)' else '' end,
      'description', '**' || to_char(v_ini, 'DD/MM') || ' a ' || to_char(v_fim, 'DD/MM/YYYY') || '**' || v_var
        || case when v_qtd = 0 then E'\n\nNenhuma venda registrada nesta semana.' else '' end,
      'color', 2001125,
      'fields', v_campos));

  -- Ações (Elites): seção própria, com o resumo e quanto cada pessoa somou.
  if coalesce((r->'acoes'->>'quantidade')::int, 0) > 0 then
    v_embeds := v_embeds || jsonb_build_array(jsonb_build_object(
      'title', '⚔️ Relatório de Ações',
      'description', public._descricao_meta(v_ini, v_fim, (r->>'meta_acao')::numeric, (r->>'percentual_bonus_acao')::numeric),
      'color', 15105570,
      'fields', jsonb_build_array(
        public._campo('⚔️ Ações', '**' || (r->'acoes'->>'quantidade') || '** · 🏆 ' || (r->'acoes'->>'vitorias') || ' vitória'
          || case when (r->'acoes'->>'vitorias')::int = 1 then '' else 's' end
          || case coalesce((r->'acoes'->>'empates')::int, 0) when 0 then '' when 1 then ' · 🤝 1 empate' else ' · 🤝 ' || (r->'acoes'->>'empates') || ' empates' end),
        public._campo('💰 Ganho', '**' || public._formatar_valor((r->'acoes'->>'valor')::numeric) || '**'),
        public._campo('🎁 Bônus', public._formatar_valor((r->'acoes'->>'bonus')::numeric)),
        public._campo('🎒 Itens perdidos', public._formatar_valor((r->'acoes'->>'custo')::numeric)),
        public._campo(case when coalesce((r->'acoes'->>'lucro')::numeric, 0) < 0 then '📉 Prejuízo' else '📈 Lucro' end,
          '**' || public._formatar_valor(abs((r->'acoes'->>'lucro')::numeric)) || '**'))
        || public._campo_tabela('👥 Participantes', public._tabela_metas(r->'acao_metas', (r->>'meta_acao')::numeric))));
  end if;

  -- Metas de P1: seção própria.
  if coalesce((r->'metas_p1'->>'quantidade')::int, 0) > 0 or coalesce((r->'metas_p1'->>'custo')::numeric, 0) > 0
     or jsonb_array_length(coalesce(r->'p1_itens', '[]')) > 0 then
    -- resultado de cada P1: dinheiro limpo - produtos pegos
    select public._col('Nome', 13) || public._col('Itens', 11, true) || public._col('Resultado', 12, true) || E'\n'
           || string_agg(public._col(e->>'nome', 13) || public._col(public._num((e->>'custo')::numeric), 11, true)
                || public._col(public._num((e->>'lucro')::numeric), 12, true), E'\n' order by ord) filter (where ord <= 20)
           || case when count(*) > 20 then E'\n… e mais ' || (count(*) - 20) else '' end
      into v_linhas
      from jsonb_array_elements(coalesce(r->'p1_metas', '[]')) with ordinality t (e, ord);
    -- movimento dos itens na semana, um bloco por P1
    select string_agg(texto, E'\n' order by n) filter (where n <= 22) || case when count(*) > 22 then E'\n…' else '' end into v_movim
      from (
        select row_number() over (order by ord, k) as n, texto from (
          select ord, 0::bigint as k, '> ' || left(e->>'nome', 30) as texto from jsonb_array_elements(coalesce(r->'p1_itens', '[]')) with ordinality t (e, ord)
          union all
          select ord, k, public._col(i->>'nome', 14) || public._col(i->>'retirados', 6, true) || public._col(i->>'usados', 6, true)
                 || public._col(i->>'perdidos', 6, true) || public._col(i->>'saldo', 6, true)
          from jsonb_array_elements(coalesce(r->'p1_itens', '[]')) with ordinality t (e, ord)
          cross join lateral jsonb_array_elements(e->'itens') with ordinality u (i, k)) x) y;
    v_movim := public._col('Item', 14) || public._col('Pegou', 6, true) || public._col('Usou', 6, true) || public._col('Perd.', 6, true)
      || public._col('Falta', 6, true) || E'\n' || v_movim;
    -- quem chegou ao fim da semana com itens sem prestação de contas
    select string_agg(texto, E'\n' order by ord) filter (where ord <= 10) || case when count(*) > 10 then E'\n… e mais ' || (count(*) - 10) else '' end
      into v_contas
      from (select row_number() over (order by ord) as ord,
                   left('**' || left(e->>'nome', 30) || '** · ' || public._formatar_valor((e->>'pendente')::numeric) || ' · '
                     || (select string_agg((i->>'saldo') || '× ' || (i->>'nome'), ', ') from jsonb_array_elements(e->'itens') i where (i->>'saldo')::numeric > 0), 95) as texto
            from jsonb_array_elements(coalesce(r->'p1_itens', '[]')) with ordinality t (e, ord)
            where exists (select 1 from jsonb_array_elements(e->'itens') i where (i->>'saldo')::numeric > 0)) x;
    v_embeds := v_embeds || jsonb_build_array(jsonb_build_object(
      'title', '🎯 Relatório de P1',
      'description', public._descricao_meta(v_ini, v_fim, (r->>'meta_p1')::numeric, (r->>'percentual_bonus_p1')::numeric),
      'color', 15844367,
      'fields', jsonb_build_array(
        public._campo('🎯 Entradas', '**' || (r->'metas_p1'->>'quantidade') || '**'),
        public._campo('💵 Dinheiro sujo', '**' || public._formatar_valor((r->'metas_p1'->>'valor')::numeric) || '**'),
        public._campo('🫧 Limpo após a lavagem', public._formatar_valor(coalesce((r->'metas_p1'->>'limpo')::numeric, 0))),
        public._campo('🎁 Bônus (dinheiro limpo)', public._formatar_valor((r->'metas_p1'->>'bonus')::numeric)),
        public._campo('📦 Custo dos itens', public._formatar_valor(coalesce((r->'metas_p1'->>'custo')::numeric, 0))),
        public._campo(case when coalesce((r->'metas_p1'->>'lucro')::numeric, 0) < 0 then '📉 Prejuízo' else '📈 Lucro' end,
          '**' || public._formatar_valor(abs(coalesce((r->'metas_p1'->>'lucro')::numeric, 0))) || '**'),
        public._campo('🏦 Depositar no painel', '**' || public._formatar_valor(coalesce((r->'metas_p1'->>'limpo')::numeric, 0)) || '**'))
        || public._campo_tabela('👥 P1', public._tabela_metas(r->'p1_metas', (r->>'meta_p1')::numeric))
        || case when coalesce((r->'metas_p1'->>'custo')::numeric, 0) > 0
                then public._campo_tabela('📦 Itens pegos × resultado', v_linhas) else '[]'::jsonb end
        || public._campo_tabela('🧾 Prestação de contas dos itens', v_movim)
        || case when v_movim is null then '[]'::jsonb
                else jsonb_build_array(public._campo(case when v_contas is null then '✅ Contas em dia' else '⚠️ Não prestaram contas' end,
                                                     coalesce(v_contas, 'Todos os itens retirados foram usados ou perdidos.'), false)) end));
  end if;

  -- Pagamentos: o que falta pagar a cada pessoa, somando comissão e bônus (até 20 linhas).
  select string_agg(public._col(x.e->>'nome', 16) || ' ' || public._col(coalesce(nullif(x.e->>'id_pagamento', ''), '-'), 9)
                    || public._col(public._num(x.pendente), 11, true), E'\n' order by x.pos) filter (where x.pos <= 20)
         || case when count(*) > 20 then E'\n… e mais ' || (count(*) - 20) else '' end,
         coalesce(sum(x.pendente), 0)
    into v_linhas, v_pendente
    from (select e, (e->>'pendente')::numeric as pendente, row_number() over (order by (e->>'pendente')::numeric desc, ord) as pos
          from jsonb_array_elements(coalesce(r->'por_vendedor', '[]')) with ordinality t (e, ord)
          where (e->>'pendente')::numeric > 0) x;
  if v_pendente > 0 then
    v_embeds := v_embeds || jsonb_build_array(jsonb_build_object(
      'title', '⏳ Pagamentos pendentes',
      'description', 'Comissão das vendas + bônus de ações e P1  ·  total **' || public._formatar_valor(v_pendente) || '**',
      'color', 3066993,
      'fields', public._campo_tabela('💸 A pagar', v_linhas)));
  end if;

  -- Previsão da próxima semana.
  if jsonb_array_length(coalesce(r->'previsao'->'produtos', '[]')) > 0 then
    select coalesce(jsonb_agg(jsonb_build_object('name', '🫧 Lavagem prevista', 'value', '**' || public._formatar_valor((e->>'bruto')::numeric) || '**', 'inline', true)), '[]'::jsonb)
      into v_prev
      from jsonb_array_elements(r->'previsao'->'produtos') e where (e->>'servico')::boolean;
    select string_agg(public._col(e->>'nome', 20) || public._col(public._num((e->>'quantidade')::numeric), 6, true)
                      || public._col(public._num((e->>'total')::numeric), 11, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(r->'previsao'->'produtos') with ordinality t (e, ord)
      where not (e->>'servico')::boolean and ord <= 10;
    v_prev := v_prev || public._campo_tabela('📦 Vendas esperadas', v_linhas);
    select string_agg(public._col(e->>'nome', 25) || public._col(public._qtd((e->>'quantidade')::numeric), 12, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(coalesce(r->'previsao'->'craft', '[]')) with ordinality t (e, ord) where ord <= 10;
    v_prev := v_prev || public._campo_tabela('🧰 Craft previsto', v_linhas);
    v_embeds := v_embeds || jsonb_build_array(jsonb_build_object(
      'title', '🔮 Previsão da próxima semana',
      'description', '**' || to_char((r->'previsao'->>'inicio')::date, 'DD/MM') || ' a '
        || to_char((r->'previsao'->>'fim')::date, 'DD/MM/YYYY') || '**  ·  média das últimas '
        || (r->'previsao'->>'semanas') || ' semana' || case when (r->'previsao'->>'semanas')::int = 1 then '' else 's' end,
      'color', 10181046,
      'fields', v_prev));
  end if;
  v_embeds := jsonb_set(v_embeds, array[(jsonb_array_length(v_embeds) - 1)::text, 'footer'],
                        jsonb_build_object('text', 'Calculadora ' || c.nome_organizacao, 'icon_url', v_logo));
  v_embeds := jsonb_set(v_embeds, array[(jsonb_array_length(v_embeds) - 1)::text, 'timestamp'],
                        to_jsonb(to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')));

  return jsonb_strip_nulls(jsonb_build_object(
    'username', c.nome_organizacao || ' — Relatórios',
    'avatar_url', v_logo,
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb),
    'content', case when p_simulado then '🧪 **Simulação do relatório semanal** — dados fictícios, só para aprovar o visual.' end,
    'embeds', v_embeds));
end;
$$;

-- Envia o relatório da semana que começa em p_inicio para o webhook de relatórios.
create or replace function public._enviar_relatorio(p_inicio date)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v_ini date := public._inicio_semana(p_inicio);
  r jsonb;
  v_url text;
begin
  select * into c from public.configuracoes where id = 1;
  v_url := coalesce(nullif(c.webhook_relatorios, ''), nullif(c.webhook_vendas, ''));
  if v_url is null then
    raise exception 'Nenhum webhook do Discord configurado.';
  end if;
  r := public._relatorio(v_ini, v_ini + 6);
  r := r || jsonb_build_object('total_anterior', (public._relatorio(v_ini - 7, v_ini - 1))->'total');
  perform net.http_post(url := v_url, body := public._corpo_relatorio(r, false));
  return r;
end;
$$;

create or replace function public.enviar_relatorio_discord(p_inicio date)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
begin
  if not public.tem_permissao('ver_relatorio') then
    raise exception 'Acesso negado.';
  end if;
  return public._enviar_relatorio(p_inicio);
end;
$$;

-- Envia um relatório com dados fictícios (produtos reais, números inventados) para aprovar o visual.
create or replace function public.enviar_relatorio_simulado()
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v_url text;
  v_ini date := public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date) - 7;
  v_prod jsonb;
  v_total numeric;
  v_pct numeric;
  v_vend jsonb;
  r jsonb;
begin
  -- (sem usuário = SQL Editor do Supabase; pelo site, só DEV ou líder)
  if auth.uid() is not null and not (public._e_dev() or public._e_lider()) then
    raise exception 'Só o DEV ou o líder podem enviar a simulação.';
  end if;
  select * into c from public.configuracoes where id = 1;
  v_url := coalesce(nullif(c.webhook_relatorios, ''), nullif(c.webhook_vendas, ''));
  if v_url is null then
    raise exception 'Configure o webhook de relatórios na aba Discord.';
  end if;
  v_pct := c.percentual_comissao;

  select coalesce(jsonb_agg(jsonb_build_object(
           'nome', p.nome, 'icone', p.icone, 'imagem', p.imagem, 'quantidade', p.q, 'total', p.q * p.preco_sem_parceria,
           'craft', coalesce((select jsonb_agg(jsonb_build_object('nome', m->>'material', 'quantidade', (m->>'quantidade')::numeric))
                              from jsonb_array_elements(public._craft_total(p.craft, p.q)) m), '[]'::jsonb))
         order by p.q * p.preco_sem_parceria desc), '[]'::jsonb)
    into v_prod
    from (select pr.*, (array[14, 11, 9, 7, 6, 4, 3, 2, 2, 1])[row_number() over (order by pr.ordem, pr.nome)] as q
          from public.produtos pr where pr.ativo order by pr.ordem, pr.nome limit 10) p;
  select coalesce(sum((e->>'total')::numeric), 0) into v_total from jsonb_array_elements(v_prod) e;

  v_vend := jsonb_build_array(
    jsonb_build_object('nome', 'Vendedor Exemplo 1', 'quantidade', 9, 'total', round(v_total * 0.38), 'comissao', round(v_total * 0.38 * v_pct * 0.9), 'pago', round(v_total * 0.38 * v_pct * 0.9), 'pendente', 0, 'id_pagamento', '10234'),
    jsonb_build_object('nome', 'Vendedor Exemplo 2', 'quantidade', 7, 'total', round(v_total * 0.27), 'comissao', round(v_total * 0.27 * v_pct * 0.9), 'pago', 0, 'pendente', round(v_total * 0.27 * v_pct * 0.9), 'id_pagamento', '20871'),
    jsonb_build_object('nome', 'Vendedor Exemplo 3', 'quantidade', 5, 'total', round(v_total * 0.2), 'comissao', round(v_total * 0.2 * v_pct * 0.9), 'pago', round(v_total * 0.1 * v_pct), 'pendente', round(v_total * 0.2 * v_pct * 0.9) - round(v_total * 0.1 * v_pct), 'id_pagamento', '33310'),
    jsonb_build_object('nome', 'Vendedor Exemplo 4', 'quantidade', 3, 'total', v_total - round(v_total * 0.38) - round(v_total * 0.27) - round(v_total * 0.2), 'comissao', round((v_total * 0.15) * v_pct * 0.9), 'pago', 0, 'pendente', round((v_total * 0.15) * v_pct * 0.9)),
    -- quem só fez ações ou P1: aparece nas seções próprias e nos pagamentos, não em Vendedores
    jsonb_build_object('nome', 'Elite Exemplo 1', 'quantidade', 0, 'total', 0, 'pendente', 12000, 'id_pagamento', '41822'),
    jsonb_build_object('nome', 'P1 Exemplo 1', 'quantidade', 0, 'total', 0, 'pendente', 5650, 'id_pagamento', '50937'));

  r := jsonb_build_object(
    'inicio', v_ini, 'fim', v_ini + 6,
    'quantidade', 24, 'total', v_total, 'total_anterior', round(v_total * 0.86),
    'total_com_parceria', round(v_total * 0.62), 'total_sem_parceria', v_total - round(v_total * 0.62),
    'comissao', round(v_total * v_pct * 0.9), 'percentual_comissao', v_pct,
    'por_vendedor', v_vend,
    'acoes', jsonb_build_object('quantidade', 4, 'vitorias', 2, 'empates', 1, 'valor', 240000, 'bonus', 12000, 'custo', 35000, 'lucro', 205000),
    'meta_acao', 100000, 'percentual_bonus_acao', 0.05,
    'acao_metas', jsonb_build_array(
      jsonb_build_object('nome', 'Elite Exemplo 1', 'quantidade', 3, 'entregue', 240000, 'atingiu', true, 'bonus', 12000),
      jsonb_build_object('nome', 'Elite Exemplo 2', 'quantidade', 1, 'entregue', 60000, 'atingiu', false, 'bonus', 0)),
    'metas_p1', jsonb_build_object('quantidade', 3, 'valor', 220000, 'limpo', 187000, 'bonus', 5650, 'custo', 80000, 'lucro', 107000, 'pendente', 28000),
    'p1_itens', jsonb_build_array(
      jsonb_build_object('nome', 'P1 Exemplo 2', 'pendente', 28000, 'itens', jsonb_build_array(
        jsonb_build_object('nome', 'C4', 'retirados', 10, 'usados', 2, 'perdidos', 1, 'saldo', 7, 'valor', 28000))),
      jsonb_build_object('nome', 'P1 Exemplo 1', 'pendente', 0, 'itens', jsonb_build_array(
        jsonb_build_object('nome', 'C4', 'retirados', 10, 'usados', 9, 'perdidos', 1, 'saldo', 0, 'valor', 0)))),
    'meta_p1', 100000, 'percentual_bonus_p1', 0.05,
    'p1_metas', jsonb_build_array(
      jsonb_build_object('nome', 'P1 Exemplo 1', 'quantidade', 2, 'entregue', 180000, 'atingiu', true, 'bonus', 5650, 'custo', 40000, 'lucro', 113000),
      jsonb_build_object('nome', 'P1 Exemplo 2', 'quantidade', 1, 'entregue', 40000, 'atingiu', false, 'bonus', 0, 'custo', 40000, 'lucro', -6000)),
    'por_parceria', jsonb_build_array(
      jsonb_build_object('nome', 'Organização Alfa', 'quantidade', 8, 'total', round(v_total * 0.34)),
      jsonb_build_object('nome', 'Organização Beta', 'quantidade', 5, 'total', round(v_total * 0.28)),
      jsonb_build_object('nome', 'Pista (sem parceria)', 'quantidade', 11, 'total', v_total - round(v_total * 0.62))),
    'por_produto', v_prod,
    'craft', coalesce((select jsonb_agg(jsonb_build_object('nome', nome, 'quantidade', q) order by nome)
                       from (select m->>'nome' as nome, sum((m->>'quantidade')::numeric) as q
                             from jsonb_array_elements(v_prod) e, jsonb_array_elements(e->'craft') m group by 1) s), '[]'::jsonb));

  perform net.http_post(url := v_url, body := public._corpo_relatorio(r, true));
end;
$$;

-- Usado pelo agendamento (a cada minuto): envia o relatório uma vez por semana, no dia e horário escolhidos
-- (horário de Brasília). Vale o último horário de envio que já passou (o desta semana ou, logo depois da virada,
-- o da anterior, ex.: domingo 23:59 checado à 00:00 de segunda), com até 6 h de atraso; relatorio_ultima_semana
-- guarda a semana desse horário. A semana do relatório: no domingo, a que está fechando; nos outros dias, a anterior.
create or replace function public._relatorio_automatico()
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v_agora timestamp := now() at time zone 'America/Sao_Paulo';
  v_semana date := public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date);
  v_ciclo date;
  v_momento timestamp;
begin
  select * into c from public.configuracoes where id = 1;
  if not c.relatorio_automatico then return; end if;
  v_ciclo := v_semana;
  v_momento := (v_ciclo + (c.relatorio_dia - 1)) + c.relatorio_hora;
  if v_momento > v_agora then
    v_ciclo := v_semana - 7;
    v_momento := (v_ciclo + (c.relatorio_dia - 1)) + c.relatorio_hora;
  end if;
  if v_agora - v_momento > interval '6 hours' then return; end if;
  if c.relatorio_ultima_semana is not null and c.relatorio_ultima_semana >= v_ciclo then return; end if;
  update public.configuracoes set relatorio_ultima_semana = v_ciclo where id = 1;
  perform public._enviar_relatorio(case when c.relatorio_dia = 7 then v_ciclo else v_ciclo - 7 end);
end;
$$;

-- Testa o webhook informado (botão "Testar" nas configurações).
create or replace function public.testar_webhook(p_url text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
begin
  if not public._e_dev() then
    raise exception 'Só o DEV pode configurar o Discord.';
  end if;
  if p_url !~ '^https://(canary\.|ptb\.)?(discord|discordapp)\.com/api/webhooks/' then
    raise exception 'URL de webhook do Discord inválida.';
  end if;
  perform net.http_post(url := p_url, body := jsonb_build_object(
    'username', (select nome_organizacao from public.configuracoes where id = 1) || ' — Teste',
    'content', '✅ Webhook configurado com sucesso na calculadora.'
  ));
end;
$$;

-- Registra o pagamento semanal de um usuário (comissão das vendas + bônus das ações e metas de P1) e avisa no Discord.
-- O valor é calculado aqui (o que ainda falta pagar), nunca vem do navegador.
drop function if exists public.registrar_pagamento(uuid, date, text);
-- p_chave: a chave da linha do relatório (id do cadastro, ou 'd:<id do Discord>' de participante de ação sem cadastro).
create or replace function public.registrar_pagamento(p_chave text, p_semana_inicio date, p_observacao text default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  vd public.vendedores;
  eu public.vendedores;
  r jsonb;
  v_ini date := public._inicio_semana(p_semana_inicio);
  v_comissao numeric;
  v_vendas numeric;
  v_bonus_acoes numeric;
  v_bonus_p1 numeric;
  v_pago numeric;
  v_valor numeric;
  v_obs text := nullif(btrim(coalesce(p_observacao, '')), '');
  v_nome text;
  v_discord text;
  v_quem text;
  v_url text;
  v_id uuid;
  v_campos jsonb;
begin
  if not public.tem_permissao('registrar_pagamento') then
    raise exception 'Você não tem permissão para registrar pagamentos.';
  end if;
  if v_ini is null then
    raise exception 'Semana inválida.';
  end if;
  if coalesce(p_chave, '') = '' then
    raise exception 'Informe quem recebe.';
  end if;
  if length(v_obs) > 300 then
    raise exception 'A observação pode ter no máximo 300 caracteres.';
  end if;

  -- Evita pagamento em dobro com dois cliques (ou dois admins) ao mesmo tempo.
  perform pg_advisory_xact_lock(hashtext('pagamento:' || p_chave || ':' || v_ini::text));

  -- A linha da pessoa no relatório da semana (comissão + bônus, já descontado o que foi pago).
  select e into r from jsonb_array_elements(public._relatorio(v_ini, v_ini + 6)->'por_vendedor') e where e->>'chave' = p_chave;
  if r is null then
    raise exception 'Não há valor a pagar para esta pessoa nesta semana.';
  end if;
  v_vendas := (r->>'comissao')::numeric;
  v_bonus_acoes := (r->>'bonus_acoes')::numeric;
  v_bonus_p1 := (r->>'bonus_p1')::numeric;
  v_comissao := (r->>'a_pagar')::numeric;
  v_pago := (r->>'pago')::numeric;
  v_valor := (r->>'pendente')::numeric;
  if v_valor <= 0 then
    raise exception 'Não há valor pendente para esta pessoa nesta semana.';
  end if;

  if r->>'vendedor_id' is not null then select * into vd from public.vendedores where id = (r->>'vendedor_id')::uuid; end if;
  eu := public._vendedor_atual();
  v_nome := coalesce(vd.nome_discord, vd.nome, r->>'nome');
  v_discord := coalesce(nullif(vd.discord_id, ''), nullif(r->>'discord_id', ''));
  v_quem := coalesce(eu.nome_discord, eu.nome, 'Administrador');

  insert into public.pagamentos (vendedor_id, vendedor_nome, discord_id, chave, semana_inicio, valor, observacao, pago_por_discord, pago_por_nome)
  values (vd.id, v_nome, v_discord, p_chave, v_ini, v_valor, v_obs, public._discord_id(), v_quem)
  returning id into v_id;

  -- Notificação (🔔) só para quem recebeu (quem tem cadastro).
  if vd.id is not null then
    insert into public.novidades (tipo, titulo, descricao, publicada, autor_uid, autor, para_vendedor)
    values ('pagamento', 'Pagamento recebido: ' || public._formatar_valor(v_valor),
      concat_ws(' · ', 'Pagamento da semana ' || to_char(v_ini, 'DD/MM') || ' a ' || to_char(v_ini + 6, 'DD/MM/YYYY'),
        case when v_bonus_acoes + v_bonus_p1 > 0 then 'comissão ' || public._formatar_valor(v_vendas)
          || case when v_bonus_acoes > 0 then ' + bônus de ações ' || public._formatar_valor(v_bonus_acoes) else '' end
          || case when v_bonus_p1 > 0 then ' + bônus de P1 ' || public._formatar_valor(v_bonus_p1) else '' end end,
        'Pago por ' || v_quem, v_obs),
      true, auth.uid(), v_quem, vd.id);
  end if;

  -- Aviso no Discord (falha no envio não desfaz o pagamento).
  begin
    select * into c from public.configuracoes where id = 1;
    v_url := coalesce(nullif(c.webhook_pagamentos, ''), nullif(c.webhook_relatorios, ''), nullif(c.webhook_vendas, ''));
    if v_url is not null then
      v_campos := jsonb_build_array(
        jsonb_build_object('name', '👤 Recebe', 'value',
          case when v_discord is not null then '<@' || v_discord || '>' || E'\n' || v_nome else v_nome end, 'inline', true),
        jsonb_build_object('name', '🗓️ Semana', 'value', to_char(v_ini, 'DD/MM') || ' a ' || to_char(v_ini + 6, 'DD/MM/YYYY'), 'inline', true),
        jsonb_build_object('name', '💰 Valor pago', 'value', '**' || public._formatar_valor(v_valor) || '**', 'inline', true),
        jsonb_build_object('name', '🆔 ID para pagamento', 'value', coalesce('`' || nullif(vd.id_pagamento, '') || '`', '—'), 'inline', true),
        jsonb_build_object('name', '✍️ Pago por', 'value', v_quem, 'inline', true)
      );
      if v_bonus_acoes + v_bonus_p1 > 0 then
        v_campos := v_campos || jsonb_build_object('name', '🧾 Composição', 'value',
          '🤑 Comissão ' || public._formatar_valor(v_vendas)
          || case when v_bonus_acoes > 0 then E'\n⚔️ Bônus de ações ' || public._formatar_valor(v_bonus_acoes) else '' end
          || case when v_bonus_p1 > 0 then E'\n🎯 Bônus de P1 ' || public._formatar_valor(v_bonus_p1) else '' end, 'inline', true);
      end if;
      if v_pago > 0 then
        v_campos := v_campos || jsonb_build_object('name', 'Total pago na semana', 'value',
          public._formatar_valor(v_comissao) || ' (já tinha ' || public._formatar_valor(v_pago) || ')', 'inline', true);
      end if;
      if v_obs is not null then
        v_campos := v_campos || jsonb_build_object('name', 'Observação', 'value', v_obs);
      end if;
      perform net.http_post(url := v_url, body := jsonb_build_object(
        'username', c.nome_organizacao || ' — Pagamentos',
        'avatar_url', public._url_imagem('img/logo.png'),
        'content', case when v_discord is not null then '💸 <@' || v_discord || '>, seu pagamento da semana foi feito!' end,
        'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb, 'users',
          case when v_discord is not null then jsonb_build_array(v_discord) else '[]'::jsonb end),
        'embeds', jsonb_build_array(jsonb_build_object(
          'title', '💸 Pagamento registrado',
          'color', 3066993,
          'fields', v_campos,
          'footer', jsonb_build_object('text', 'Calculadora ' || c.nome_organizacao),
          'timestamp', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
        ))
      ));
    end if;
  exception when others then
    raise warning 'Falha ao avisar pagamento %: %', v_id, sqlerrm;
  end;

  return jsonb_build_object('id', v_id, 'valor', v_valor, 'semana_inicio', v_ini, 'notificado', v_url is not null, 'id_pagamento', vd.id_pagamento);
end;
$$;

-- -----------------------------------------------------------------------------
-- Nomes do Discord (bot)
-- O "bot" é só uma credencial: nenhum programa fica rodando. O próprio banco
-- consulta a API do Discord (pg_net) para saber o nome de cada vendedor no
-- servidor configurado. O token do bot fica no Vault do Supabase.
-- -----------------------------------------------------------------------------

create or replace function public._token_bot()
returns text
language sql stable security definer
set search_path = public
as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'discord_bot_token' limit 1;
$$;

-- Grava (ou troca) o token do bot no Vault. O token nunca é devolvido ao site.
create or replace function public.salvar_token_bot(p_token text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_token text := trim(coalesce(p_token, ''));
  v_id uuid;
begin
  if not public._e_dev() then
    raise exception 'Só o DEV pode configurar o Discord.';
  end if;
  v_token := regexp_replace(v_token, '^Bot\s+', '', 'i');
  if v_token !~ '^[A-Za-z0-9_.\-]{50,100}$' then
    raise exception 'Token do bot inválido. Copie em Developer Portal → Bot → Reset Token.';
  end if;
  select id into v_id from vault.secrets where name = 'discord_bot_token';
  if v_id is null then
    perform vault.create_secret(v_token, 'discord_bot_token', 'Token do bot do Discord (nomes dos vendedores)');
  else
    perform vault.update_secret(v_id, v_token);
  end if;
end;
$$;

create or replace function public.discord_status()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Acesso negado.';
  end if;
  return jsonb_build_object(
    'bot_configurado', public._token_bot() is not null,
    'app_id', public._bot_app_id(),
    'servidor_id', (select discord_servidor_id from public.configuracoes where id = 1),
    'pendentes', (select count(*) from public.discord_pedidos)
  );
end;
$$;

-- ID da aplicação do bot (é a primeira parte do token, em base64). Usado no link de convite.
create or replace function public._bot_app_id()
returns text
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_parte text := split_part(coalesce(public._token_bot(), ''), '.', 1);
  v_id text;
begin
  if v_parte = '' then return null; end if;
  v_parte := translate(v_parte, '-_', '+/');
  v_parte := v_parte || repeat('=', (4 - length(v_parte) % 4) % 4);
  v_id := convert_from(decode(v_parte, 'base64'), 'UTF8');
  return case when v_id ~ '^\d{17,20}$' then v_id end;
exception when others then
  return null;
end;
$$;

-- Pede ao Discord os dados de um vendedor (ou de todos os ativos, se p_vendedor_id for nulo).
create or replace function public._discord_buscar_nomes(p_vendedor_id uuid)
returns int
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_token text := public._token_bot();
  v_servidor text := (select discord_servidor_id from public.configuracoes where id = 1);
  v record;
  v_req bigint;
  v_qtd int := 0;
begin
  if v_token is null or v_servidor is null then
    return 0;
  end if;
  delete from public.discord_pedidos where criado_em < now() - interval '1 hour';
  for v in
    select id, discord_id from public.vendedores
    where (p_vendedor_id is null and ativo) or id = p_vendedor_id
  loop
    v_req := net.http_get(
      url := 'https://discord.com/api/v10/guilds/' || v_servidor || '/members/' || v.discord_id,
      headers := jsonb_build_object('Authorization', 'Bot ' || v_token, 'User-Agent', 'BlueDragonsCalc (supabase, 1.0)')
    );
    insert into public.discord_pedidos (request_id, vendedor_id) values (v_req, v.id);
    v_qtd := v_qtd + 1;
  end loop;
  -- Na atualização geral, busca também a lista de cargos do servidor.
  if p_vendedor_id is null then
    v_req := net.http_get(
      url := 'https://discord.com/api/v10/guilds/' || v_servidor || '/roles',
      headers := jsonb_build_object('Authorization', 'Bot ' || v_token, 'User-Agent', 'BlueDragonsCalc (supabase, 1.0)')
    );
    insert into public.discord_pedidos (request_id, tipo) values (v_req, 'cargos');
  end if;
  return v_qtd;
end;
$$;

-- Lê as respostas que já chegaram e atualiza os nomes.
create or replace function public._discord_aplicar_nomes()
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  r record;
  v_corpo jsonb;
  v_nome text;
  v_atualizados int := 0;
  v_fora int := 0;
  v_erro text;
begin
  for r in
    select p.request_id, p.vendedor_id, p.tipo, h.status_code, h.content, h.error_msg, h.timed_out
    from public.discord_pedidos p
    join net._http_response h on h.id = p.request_id
  loop
    begin
      v_corpo := r.content::jsonb;
    exception when others then
      v_corpo := null;
    end;

    if r.tipo = 'cargos' and r.status_code = 200 and jsonb_typeof(v_corpo) = 'array' then
      -- Lista de cargos do servidor (sem @everyone e sem cargos de bots/integrações).
      delete from public.discord_cargos where true; -- o Supabase recusa DELETE sem WHERE
      insert into public.discord_cargos (id, nome, cor, posicao)
      select c->>'id', left(c->>'name', 100), coalesce((c->>'color')::int, 0), coalesce((c->>'position')::int, 0)
      from jsonb_array_elements(v_corpo) c
      where c->>'id' <> (select discord_servidor_id from public.configuracoes where id = 1)
        and not coalesce((c->>'managed')::boolean, false);
    elsif r.status_code = 200 and v_corpo is not null then
      v_nome := coalesce(nullif(v_corpo->>'nick', ''), nullif(v_corpo->'user'->>'global_name', ''), v_corpo->'user'->>'username');
      update public.vendedores
         set nome_discord = left(v_nome, 40), no_servidor = true, nome_discord_em = now(),
             cargos = coalesce(array(select jsonb_array_elements_text(v_corpo->'roles')), '{}'),
             avatar = case
               when coalesce(v_corpo->>'avatar', '') ~ '^[a-z0-9_]+$' then
                 'https://cdn.discordapp.com/guilds/' || (select discord_servidor_id from public.configuracoes where id = 1)
                 || '/users/' || (v_corpo->'user'->>'id') || '/avatars/' || (v_corpo->>'avatar') || '.png?size=128'
               when coalesce(v_corpo->'user'->>'avatar', '') ~ '^[a-z0-9_]+$' then
                 'https://cdn.discordapp.com/avatars/' || (v_corpo->'user'->>'id') || '/' || (v_corpo->'user'->>'avatar') || '.png?size=128'
             end
       where id = r.vendedor_id;
      v_atualizados := v_atualizados + 1;
    elsif r.status_code = 404 and (v_corpo->>'code') = '10007' then
      -- Unknown Member: a pessoa não está no servidor (perde os cargos).
      update public.vendedores set no_servidor = false, cargos = '{}', nome_discord_em = now() where id = r.vendedor_id;
      v_fora := v_fora + 1;
    else
      v_erro := case
        when r.status_code = 401 then 'Token do bot inválido. Gere um novo e salve de novo.'
        when (v_corpo->>'code') = '10004' or r.status_code = 403 then 'O bot não está no servidor configurado. Convide o bot para o servidor.'
        when r.status_code = 429 then 'O Discord limitou as consultas. Tente de novo em alguns minutos.'
        when r.timed_out then 'O Discord não respondeu a tempo.'
        else 'Erro do Discord: ' || coalesce(r.status_code::text, '') || ' ' || coalesce(left(v_corpo->>'message', 120), r.error_msg, '')
      end;
    end if;
    delete from public.discord_pedidos where request_id = r.request_id;
  end loop;

  return jsonb_build_object('atualizados', v_atualizados, 'fora_do_servidor', v_fora, 'erro', v_erro,
                            'pendentes', (select count(*) from public.discord_pedidos));
end;
$$;

create or replace function public.discord_buscar_nomes(p_vendedor_id uuid default null)
returns int
language plpgsql volatile security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Acesso negado.';
  end if;
  if public._token_bot() is null then
    raise exception 'Configure o token do bot na aba Discord.';
  end if;
  if (select discord_servidor_id from public.configuracoes where id = 1) is null then
    raise exception 'Configure o ID do servidor na aba Discord.';
  end if;
  return public._discord_buscar_nomes(p_vendedor_id);
end;
$$;

-- Chamado pelo site logo após o login: atualiza nome e cargos de quem entrou
-- (no máximo uma consulta a cada 2 minutos por pessoa). O site chama duas vezes:
-- a primeira pede ao Discord, a segunda (1-2 s depois) aplica a resposta.
create or replace function public.atualizar_meu_discord()
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v public.vendedores := public._vendedor_atual();
  v_pendente boolean;
begin
  if v.id is null then
    return jsonb_build_object('pedido', false);
  end if;
  perform public._discord_aplicar_nomes();
  v := public._vendedor_atual(); -- recarrega: a resposta pode ter acabado de ser aplicada
  if v.id is null then
    return jsonb_build_object('pedido', false);
  end if;
  select exists (select 1 from public.discord_pedidos where vendedor_id = v.id) into v_pendente;
  if v_pendente then
    return jsonb_build_object('pedido', true);
  end if;
  if v.nome_discord_em is not null and v.nome_discord_em > now() - interval '2 minutes' then
    return jsonb_build_object('pedido', false);
  end if;
  return jsonb_build_object('pedido', public._discord_buscar_nomes(v.id) > 0);
end;
$$;

create or replace function public.discord_aplicar_nomes()
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Acesso negado.';
  end if;
  return public._discord_aplicar_nomes();
end;
$$;

-- -----------------------------------------------------------------------------
-- Fórum de parceiros no Discord
-- Dentro da categoria configurada, o bot mantém um fórum para cada produto que as
-- parcerias vendem (arma, munição…) e um post por parceria em cada fórum.
-- O post é atualizado quando a parceria muda e apagado quando ela é encerrada
-- (ou deixa de vender o produto). Roda a cada minuto e logo após salvar uma parceria.
-- -----------------------------------------------------------------------------

-- Uma chamada à API do Discord (síncrona, com a extensão http).
-- (criada sem checar o corpo: se a extensão http ainda não estiver ativa, o resto do script roda igual)
set check_function_bodies = off;
create or replace function public._discord_api(p_metodo text, p_caminho text, p_corpo jsonb default null)
returns table (status int, corpo jsonb)
language plpgsql volatile security definer
set search_path = public, extensions
as $$
declare
  v_resp extensions.http_response;
  v_corpo jsonb;
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '5000');
  v_resp := extensions.http((
    p_metodo,
    'https://discord.com/api/v10' || p_caminho,
    array[extensions.http_header('Authorization', 'Bot ' || public._token_bot()),
          extensions.http_header('User-Agent', 'BlueDragonsCalc (supabase, 1.0)')],
    'application/json',
    case when p_corpo is null then null else p_corpo::text end
  )::extensions.http_request);
  begin
    v_corpo := nullif(v_resp.content, '')::jsonb;
  exception when others then
    v_corpo := jsonb_build_object('message', left(v_resp.content, 200));
  end;
  return query select v_resp.status, v_corpo;
end;
$$;
reset check_function_bodies;

-- Nome do emoji de um produto: bd_ + nome sem acento (só letras, números e _; até 32 caracteres).
create or replace function public._emoji_nome(p_nome text)
returns text
language sql stable
as $$
  select 'bd_' || coalesce(nullif(left(regexp_replace(replace(public._chave_produto(p_nome), '-', '_'), '[^a-z0-9_]', '', 'g'), 29), ''), 'produto');
$$;

-- Baixa a imagem do produto e devolve no formato que o Discord pede (data:image/png;base64,…).
set check_function_bodies = off;
create or replace function public._emoji_imagem(p_url text)
returns text
language plpgsql volatile security definer
set search_path = public, extensions
as $$
declare
  r extensions.http_response;
  b bytea;
  v_tipo text;
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '5000');
  r := extensions.http_get(p_url);
  v_tipo := split_part(coalesce(r.content_type, ''), ';', 1);
  if r.status <> 200 or v_tipo not in ('image/png', 'image/jpeg', 'image/gif', 'image/webp') then
    raise exception 'imagem % não abriu (HTTP %, %)', p_url, r.status, coalesce(nullif(v_tipo, ''), 'sem tipo');
  end if;
  b := extensions.text_to_bytea(r.content);
  if length(b) > 256000 then raise exception 'imagem % passa de 256 KB (limite do Discord para emojis)', p_url; end if;
  return 'data:' || v_tipo || ';base64,' || replace(encode(b, 'base64'), E'\n', '');
end;
$$;
reset check_function_bodies;

-- Cria, renomeia e apaga os emojis dos produtos (agendado a cada minuto e logo depois de salvar um produto).
create or replace function public._emojis_sincronizar(p_limite int default 5, p_forcar boolean default false)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_srv text := (select discord_servidor_id from public.configuracoes where id = 1);
  r record;
  s int;
  b jsonb;
  v_img text;
  v_feitos int := 0;
begin
  if public._token_bot() is null or v_srv is null
     or not exists (select 1 from pg_extension where extname = 'http') then
    return jsonb_build_object('ativo', false);
  end if;
  if not pg_try_advisory_xact_lock(hashtext('bluedragons-emojis')) then
    return jsonb_build_object('ativo', true, 'ocupado', true);
  end if;
  if not p_forcar and exists (select 1 from public.discord_estado where chave = 'erro_emoji' and em > now() - interval '5 minutes') then
    return jsonb_build_object('ativo', true, 'erro', (select valor from public.discord_estado where chave = 'erro_emoji'));
  end if;

  -- 1. Apaga os emojis de produtos excluídos, sem imagem ou com imagem trocada (a imagem nova vira outro emoji).
  for r in
    select e.* from public.discord_emojis e left join public.produtos p on p.id = e.produto_id
    where p.id is null or coalesce(p.imagem, '') = '' or e.imagem is distinct from p.imagem
  loop
    exit when v_feitos >= p_limite;
    select x.status, x.corpo into s, b from public._discord_api('DELETE', '/guilds/' || v_srv || '/emojis/' || r.emoji_id) x;
    v_feitos := v_feitos + 1;
    if s not in (200, 204, 404) then
      insert into public.discord_estado (chave, valor, em) values ('erro_emoji', 'Emoji ' || r.nome || ': ' || public._discord_msg_erro(s, b), now())
      on conflict (chave) do update set valor = excluded.valor, em = now();
      return jsonb_build_object('ativo', true, 'erro', (select valor from public.discord_estado where chave = 'erro_emoji'));
    end if;
    delete from public.discord_emojis where produto_id = r.produto_id;
  end loop;

  -- 2. Produto renomeado: renomeia o emoji.
  for r in
    select e.*, public._emoji_nome(p.nome) as novo from public.discord_emojis e join public.produtos p on p.id = e.produto_id
    where e.nome <> public._emoji_nome(p.nome)
  loop
    exit when v_feitos >= p_limite;
    select x.status, x.corpo into s, b from public._discord_api('PATCH', '/guilds/' || v_srv || '/emojis/' || r.emoji_id,
      jsonb_build_object('name', r.novo)) x;
    v_feitos := v_feitos + 1;
    if s = 404 then
      delete from public.discord_emojis where produto_id = r.produto_id; -- apagado à mão: cria de novo abaixo
    elsif s = 200 then
      update public.discord_emojis set nome = r.novo, atualizado_em = now() where produto_id = r.produto_id;
    end if;
  end loop;

  -- 3. Produtos com imagem e sem emoji: cria.
  for r in
    select p.id, p.nome, p.imagem from public.produtos p
    where coalesce(p.imagem, '') <> '' and not exists (select 1 from public.discord_emojis e where e.produto_id = p.id)
    order by p.ordem, p.nome
  loop
    exit when v_feitos >= p_limite;
    begin
      v_img := public._emoji_imagem(public._url_imagem(r.imagem));
    exception when others then
      insert into public.discord_estado (chave, valor, em) values ('erro_emoji', 'Emoji de ' || r.nome || ': ' || sqlerrm, now())
      on conflict (chave) do update set valor = excluded.valor, em = now();
      return jsonb_build_object('ativo', true, 'erro', (select valor from public.discord_estado where chave = 'erro_emoji'));
    end;
    select x.status, x.corpo into s, b from public._discord_api('POST', '/guilds/' || v_srv || '/emojis',
      jsonb_build_object('name', public._emoji_nome(r.nome), 'image', v_img)) x;
    v_feitos := v_feitos + 1;
    if s not in (200, 201) then
      insert into public.discord_estado (chave, valor, em) values ('erro_emoji',
        'Emoji de ' || r.nome || ': ' || case when (b->>'code') = '30008' then 'o servidor não tem mais vagas de emoji (limite do Discord).'
                                              else public._discord_msg_erro(s, b) end, now())
      on conflict (chave) do update set valor = excluded.valor, em = now();
      return jsonb_build_object('ativo', true, 'erro', (select valor from public.discord_estado where chave = 'erro_emoji'));
    end if;
    insert into public.discord_emojis (produto_id, emoji_id, nome, imagem)
    values (r.id, b->>'id', b->>'name', r.imagem)
    on conflict (produto_id) do update set emoji_id = excluded.emoji_id, nome = excluded.nome, imagem = excluded.imagem, atualizado_em = now();
  end loop;

  delete from public.discord_estado where chave = 'erro_emoji';
  return jsonb_build_object('ativo', true, 'emojis', (select count(*) from public.discord_emojis));
end;
$$;

-- Logo depois de salvar ou excluir um produto no painel (sem esperar o agendamento).
create or replace function public.emojis_atualizar()
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
begin
  if not public.tem_permissao('gerenciar_produtos') then raise exception 'Acesso negado.'; end if;
  return public._emojis_sincronizar(5, false);
exception when others then
  return jsonb_build_object('erro', sqlerrm);
end;
$$;

-- Parcerias ativas × produtos que vendem (o que deve existir no fórum).
create or replace function public._forum_desejado()
returns table (parceria_id uuid, chave text, produto text)
language sql stable
as $$
  select p.id, public._chave_produto(x), min(x)
  from public.parcerias p, unnest(p.produtos) x
  where p.ativo and public._chave_produto(x) <> ''
  group by p.id, public._chave_produto(x);
$$;

-- Link público de uma imagem de parceria (caminho no bucket "parcerias").
create or replace function public._url_imagem_parceria(p_caminho text)
returns text
language sql stable
as $$
  select case when coalesce(p_caminho, '') = '' then null
    else rtrim((select supabase_url from public.configuracoes where id = 1), '/') || '/storage/v1/object/public/parcerias/' || p_caminho end;
$$;

-- Conteúdo do post de uma parceria, com as imagens cadastradas (e o hash, para só editar quando algo mudar).
create or replace function public._forum_post(p public.parcerias)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v_org text;
  v_link text;
  v_embed jsonb;
  v_embeds jsonb;
  v_img text;
begin
  select * into c from public.configuracoes where id = 1;
  v_org := c.nome_organizacao;
  v_link := c.site_url;  -- mesmo link em todos os embeds: o Discord junta as imagens numa galeria
  -- Topo: só o nome, grande. A tabela de preços aparece como imagem do post (embaixo das informações).
  v_embed := jsonb_strip_nulls(jsonb_build_object(
    'url', v_link,
    'image', case when p.img_banner is not null then jsonb_build_object('url', public._url_imagem_parceria(p.img_banner)) end,
    'description', '# ' || p.nome || coalesce(E'
' || p.observacoes, ''),
    'color', 3447003,
    'fields', jsonb_build_array(
      public._campo('📦 Vende', coalesce(nullif(array_to_string(p.produtos, ' · '), ''), '—'), false),
      public._campo('📞 Responsável / contato', p.responsavel),
      public._campo('✍️ Parceria feita por', p.feita_por_nome),
      public._campo('📅 Parceira desde', to_char(p.criado_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY'))),
    'footer', jsonb_build_object('text', 'Atualizado automaticamente pela calculadora ' || v_org)));
  v_embeds := jsonb_build_array(v_embed);
  -- Tabela de preços (acima), localização e cores da organização formam a galeria do post.
  foreach v_img in array array[p.img_localizacao, p.img_cores] loop
    continue when v_img is null;
    v_embeds := v_embeds || jsonb_build_array(jsonb_build_object('url', v_link, 'image', jsonb_build_object('url', public._url_imagem_parceria(v_img))));
  end loop;
  return jsonb_build_object('nome', left(p.nome, 100), 'embeds', v_embeds, 'hash', md5(left(p.nome, 100) || v_embeds::text));
end;
$$;

-- Mensagem amigável para um erro da API do Discord.
create or replace function public._discord_msg_erro(p_status int, p_corpo jsonb)
returns text
language sql immutable
as $f$
  select case
    when p_status = 401 then 'Token do bot inválido. Salve um token novo.'
    when p_status = 403 or (p_corpo->>'code') in ('50001', '50013') then
      'O bot não tem permissão no servidor. Ele precisa ser Administrador: abra o link de convite da aba Discord e autorize de novo.'
    when p_status = 429 then 'O Discord limitou as chamadas. Continua sozinho no próximo minuto.'
    when p_status = 0 then coalesce(p_corpo->>'message', 'Erro.')
    else 'Erro do Discord: ' || coalesce(p_status::text, '') || ' ' || coalesce(left(p_corpo->>'message', 150), '')
  end;
$f$;

create or replace function public._forum_erro(p_status int, p_corpo jsonb)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_msg text := public._discord_msg_erro(p_status, p_corpo);
begin
  insert into public.discord_estado (chave, valor, em) values ('erro', v_msg, now())
  on conflict (chave) do update set valor = excluded.valor, em = excluded.em;
  return jsonb_build_object('ativo', true, 'erro', v_msg);
end;
$$;

create or replace function public._forum_sincronizar(p_limite int default 25, p_forcar boolean default false)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v_srv text;
  v_cat text;
  r record;
  s int;
  b jsonb;
  v_feitos int := 0;
begin
  select * into c from public.configuracoes where id = 1;
  v_srv := c.discord_servidor_id;
  v_cat := c.discord_categoria_parceiros;
  if public._token_bot() is null or v_srv is null or v_cat is null then
    return jsonb_build_object('ativo', false);
  end if;
  if not exists (select 1 from pg_extension where extname = 'http') then
    return public._forum_erro(0, jsonb_build_object('message', 'Ative a extensão "http" no Supabase (Database → Extensions) e rode o schema.sql de novo.'));
  end if;
  -- Só uma sincronização por vez (cron e botão ao mesmo tempo duplicariam posts).
  if not pg_try_advisory_xact_lock(hashtext('bluedragons-forum')) then
    return jsonb_build_object('ativo', true, 'ocupado', true);
  end if;
  -- Depois de um erro, o agendamento espera 5 minutos (o botão tenta na hora).
  if not p_forcar and exists (select 1 from public.discord_estado where chave = 'erro' and em > now() - interval '5 minutes') then
    return jsonb_build_object('ativo', true, 'erro', (select valor from public.discord_estado where chave = 'erro'));
  end if;

  -- 1. Canais do servidor: confere a categoria e esquece os fóruns apagados. Só adota fóruns que o próprio bot
  --    criou (marcados no tópico); canais criados à mão na categoria nunca são alterados.
  select x.status, x.corpo into s, b from public._discord_api('GET', '/guilds/' || v_srv || '/channels') x;
  v_feitos := v_feitos + 1;
  if s <> 200 or jsonb_typeof(b) <> 'array' then return public._forum_erro(s, b); end if;
  if not exists (select 1 from jsonb_array_elements(b) e where e->>'id' = v_cat and (e->>'type')::int = 4) then
    return public._forum_erro(0, jsonb_build_object('message', 'A categoria ' || v_cat || ' não existe neste servidor (ou o bot não a enxerga).'));
  end if;
  delete from public.discord_foruns f
  where f.canal_id is not null and not exists (
    select 1 from jsonb_array_elements(b) e where e->>'id' = f.canal_id and e->>'parent_id' = v_cat);
  insert into public.discord_foruns (chave, nome, canal_id)
  select distinct on (public._chave_produto(e->>'name')) public._chave_produto(e->>'name'), e->>'name', e->>'id'
  from jsonb_array_elements(b) e
  where (e->>'type')::int = 15 and e->>'parent_id' = v_cat and public._chave_produto(e->>'name') <> ''
    and coalesce(e->>'topic', '') like '%Atualizado automaticamente pela calculadora.%'
  order by public._chave_produto(e->>'name'), (e->>'position')::int
  on conflict (chave) do update set canal_id = excluded.canal_id, nome = excluded.nome, atualizado_em = now()
    where public.discord_foruns.canal_id is null;
  delete from public.discord_posts p where not exists (select 1 from public.discord_foruns f where f.chave = p.chave);

  -- 2. Cria os fóruns que faltam (um por produto vendido).
  for r in
    select d.chave, min(d.produto) as produto
    from public._forum_desejado() d left join public.discord_foruns f on f.chave = d.chave
    where f.canal_id is null group by d.chave order by d.chave
  loop
    exit when v_feitos >= p_limite;
    select x.status, x.corpo into s, b from public._discord_api('POST', '/guilds/' || v_srv || '/channels', jsonb_build_object(
      'name', left(lower(regexp_replace(btrim(r.produto), '\s+', '-', 'g')), 100),
      'type', 15,
      'parent_id', v_cat,
      'topic', 'Parceiros que vendem ' || r.produto || '. Atualizado automaticamente pela calculadora.')) x;
    v_feitos := v_feitos + 1;
    if s not in (200, 201) then return public._forum_erro(s, b); end if;
    insert into public.discord_foruns (chave, nome, canal_id) values (r.chave, b->>'name', b->>'id')
    on conflict (chave) do update set canal_id = excluded.canal_id, nome = excluded.nome, atualizado_em = now();
  end loop;

  -- 3. Apaga os posts que não devem mais existir (parceria encerrada ou que parou de vender o produto).
  for r in
    select p.* from public.discord_posts p
    where not exists (select 1 from public._forum_desejado() d where d.parceria_id = p.parceria_id and d.chave = p.chave)
  loop
    exit when v_feitos >= p_limite;
    select x.status, x.corpo into s, b from public._discord_api('DELETE', '/channels/' || r.thread_id) x;
    v_feitos := v_feitos + 1;
    if s not in (200, 204, 404) then return public._forum_erro(s, b); end if;
    delete from public.discord_posts where parceria_id = r.parceria_id and chave = r.chave;
  end loop;

  -- 4. Cria os posts novos e atualiza os que mudaram.
  for r in
    select d.parceria_id, d.chave, f.canal_id, p.thread_id, p.hash, p.nome as nome_post, public._forum_post(pa) as post
    from public._forum_desejado() d
    join public.discord_foruns f on f.chave = d.chave and f.canal_id is not null
    join public.parcerias pa on pa.id = d.parceria_id
    left join public.discord_posts p on p.parceria_id = d.parceria_id and p.chave = d.chave
    order by pa.nome, d.chave
  loop
    continue when r.thread_id is not null and r.hash = r.post->>'hash';
    exit when v_feitos >= p_limite;
    if r.thread_id is null then
      select x.status, x.corpo into s, b from public._discord_api('POST', '/channels/' || r.canal_id || '/threads', jsonb_build_object(
        'name', r.post->>'nome',
        'auto_archive_duration', 10080,
        'message', jsonb_build_object('embeds', r.post->'embeds', 'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb)))) x;
      v_feitos := v_feitos + 1;
      if s not in (200, 201) then return public._forum_erro(s, b); end if;
      insert into public.discord_posts (parceria_id, chave, thread_id, nome, hash)
      values (r.parceria_id, r.chave, b->>'id', r.post->>'nome', r.post->>'hash')
      on conflict (parceria_id, chave) do update set thread_id = excluded.thread_id, nome = excluded.nome, hash = excluded.hash, atualizado_em = now();
    else
      -- Nome do post (e desarquiva, para poder editar).
      if r.nome_post is distinct from r.post->>'nome' then
        select x.status, x.corpo into s, b from public._discord_api('PATCH', '/channels/' || r.thread_id,
          jsonb_build_object('name', r.post->>'nome', 'archived', false)) x;
        v_feitos := v_feitos + 1;
        if s = 404 then delete from public.discord_posts where parceria_id = r.parceria_id and chave = r.chave; continue; end if;
        if s <> 200 then return public._forum_erro(s, b); end if;
      end if;
      -- A primeira mensagem do post tem o mesmo ID do post.
      select x.status, x.corpo into s, b from public._discord_api('PATCH', '/channels/' || r.thread_id || '/messages/' || r.thread_id,
        jsonb_build_object('embeds', r.post->'embeds')) x;
      v_feitos := v_feitos + 1;
      if s = 400 and (b->>'code') = '50083' then -- post arquivado: desarquiva e tenta de novo
        perform public._discord_api('PATCH', '/channels/' || r.thread_id, jsonb_build_object('archived', false));
        select x.status, x.corpo into s, b from public._discord_api('PATCH', '/channels/' || r.thread_id || '/messages/' || r.thread_id,
          jsonb_build_object('embeds', r.post->'embeds')) x;
        v_feitos := v_feitos + 2;
      end if;
      if s = 404 then -- apagado à mão: recria na próxima rodada
        delete from public.discord_posts where parceria_id = r.parceria_id and chave = r.chave;
        continue;
      end if;
      if s <> 200 then return public._forum_erro(s, b); end if;
      update public.discord_posts set hash = r.post->>'hash', nome = r.post->>'nome', atualizado_em = now()
      where parceria_id = r.parceria_id and chave = r.chave;
    end if;
  end loop;

  delete from public.discord_estado where chave = 'erro';
  insert into public.discord_estado (chave, valor, em) values ('ok', null, now())
  on conflict (chave) do update set em = excluded.em;
  return public._forum_resumo();
end;
$$;

create or replace function public._forum_resumo()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object(
    'ativo', (select discord_categoria_parceiros is not null from public.configuracoes where id = 1) and public._token_bot() is not null,
    'erro', (select valor from public.discord_estado where chave = 'erro'),
    'erro_em', (select em from public.discord_estado where chave = 'erro'),
    'ok_em', (select em from public.discord_estado where chave = 'ok'),
    'foruns', coalesce((select jsonb_agg(jsonb_build_object('nome', f.nome, 'posts', (select count(*) from public.discord_posts p where p.chave = f.chave)) order by f.nome)
                        from public.discord_foruns f where f.canal_id is not null), '[]'::jsonb),
    'faltam', (select count(*) from public._forum_desejado() d
               where not exists (select 1 from public.discord_posts p where p.parceria_id = d.parceria_id and p.chave = d.chave)),
    'emojis', (select count(*) from public.discord_emojis),
    'emojis_faltam', (select count(*) from public.produtos p where coalesce(p.imagem, '') <> ''
                      and not exists (select 1 from public.discord_emojis e where e.produto_id = p.id)),
    'erro_emoji', (select valor from public.discord_estado where chave = 'erro_emoji'));
$$;

-- Botão "Sincronizar agora" (DEV) e atualização logo após salvar uma parceria.
create or replace function public.forum_sincronizar_agora()
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
begin
  if not public._e_dev() then raise exception 'Só o DEV pode configurar o Discord.'; end if;
  perform public._emojis_sincronizar(10, true);
  return public._forum_sincronizar(10, true);
end;
$$;

create or replace function public.forum_atualizar()
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
begin
  if not (public.tem_permissao('editar_parcerias') or public.tem_permissao('encerrar_parceria')) then
    raise exception 'Acesso negado.';
  end if;
  return public._forum_sincronizar(5, false);
exception when others then
  return jsonb_build_object('erro', sqlerrm);
end;
$$;

create or replace function public.forum_status()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public._e_dev() then raise exception 'Só o DEV pode configurar o Discord.'; end if;
  return public._forum_resumo();
end;
$$;

-- -----------------------------------------------------------------------------
-- Aparência do bot no servidor: apelido e foto só deste servidor
-- (o perfil global do bot, no Developer Portal, continua igual).
-- -----------------------------------------------------------------------------

create or replace function public._bot_aparencia_json(p_srv text, m jsonb)
returns jsonb
language sql immutable
as $f$
  select jsonb_build_object(
    'id', m->'user'->>'id',
    'usuario', coalesce(m->'user'->>'global_name', m->'user'->>'username'),
    'apelido', m->>'nick',
    'foto_servidor', case when m->>'avatar' is not null then
      'https://cdn.discordapp.com/guilds/' || p_srv || '/users/' || (m->'user'->>'id') || '/avatars/' || (m->>'avatar') || '.png?size=256' end,
    'foto_padrao', case when m->'user'->>'avatar' is not null then
      'https://cdn.discordapp.com/avatars/' || (m->'user'->>'id') || '/' || (m->'user'->>'avatar') || '.png?size=256'
      else 'https://cdn.discordapp.com/embed/avatars/0.png' end
  );
$f$;

create or replace function public._bot_servidor()
returns text
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_srv text := (select discord_servidor_id from public.configuracoes where id = 1);
begin
  if not public._e_dev() then raise exception 'Só o DEV pode configurar o Discord.'; end if;
  if public._token_bot() is null then raise exception 'Salve o token do bot primeiro.'; end if;
  if v_srv is null then raise exception 'Configure o servidor do Discord primeiro.'; end if;
  if not exists (select 1 from pg_extension where extname = 'http') then
    raise exception 'Ative a extensão http no Supabase (Database → Extensions).';
  end if;
  return v_srv;
end;
$$;

-- Como o bot aparece hoje no servidor.
create or replace function public.bot_aparencia()
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_srv text := public._bot_servidor();
  s int;
  b jsonb;
begin
  select a.status, a.corpo into s, b from public._discord_api('GET', '/users/@me') a;
  if s <> 200 then raise exception '%', public._discord_msg_erro(s, b); end if;
  select a.status, a.corpo into s, b from public._discord_api('GET', '/guilds/' || v_srv || '/members/' || (b->>'id')) a;
  if s = 404 then raise exception 'O bot ainda não está no servidor. Abra o link de convite e adicione o bot.'; end if;
  if s <> 200 then raise exception '%', public._discord_msg_erro(s, b); end if;
  return public._bot_aparencia_json(v_srv, b);
end;
$$;

-- Troca o apelido e/ou a foto do bot no servidor.
-- p_nome vazio = volta ao nome do bot; p_foto = data:image/…;base64 (null = mantém); p_remover_foto = volta à foto do bot.
create or replace function public.bot_aparencia_salvar(p_nome text, p_foto text default null, p_remover_foto boolean default false)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_srv text := public._bot_servidor();
  v_nome text := nullif(trim(coalesce(p_nome, '')), '');
  v_corpo jsonb;
  s int;
  b jsonb;
begin
  if char_length(v_nome) > 32 then raise exception 'O nome do bot pode ter até 32 caracteres.'; end if;
  v_corpo := jsonb_build_object('nick', v_nome);
  if p_remover_foto then
    v_corpo := v_corpo || jsonb_build_object('avatar', null);
  elsif p_foto is not null then
    if length(p_foto) > 1400000 then raise exception 'A imagem passa de 1 MB. Use uma imagem menor.'; end if;
    if p_foto !~ '^data:image/(png|jpeg|gif);base64,[A-Za-z0-9+/=]+$' then
      raise exception 'Imagem inválida: use PNG, JPG ou GIF.';
    end if;
    v_corpo := v_corpo || jsonb_build_object('avatar', p_foto);
  end if;
  select a.status, a.corpo into s, b from public._discord_api('PATCH', '/guilds/' || v_srv || '/members/@me', v_corpo) a;
  if s = 404 then raise exception 'O bot ainda não está no servidor. Abra o link de convite e adicione o bot.'; end if;
  if s = 400 and b ? 'errors' then
    raise exception 'O Discord recusou: %', left(coalesce(b #>> '{errors,nick,_errors,0,message}', b #>> '{errors,avatar,_errors,0,message}', b->>'message'), 200);
  end if;
  if s <> 200 then raise exception '%', public._discord_msg_erro(s, b); end if;
  return public._bot_aparencia_json(v_srv, b);
end;
$$;

-- -----------------------------------------------------------------------------
-- Logs de login (diagnóstico)
-- -----------------------------------------------------------------------------

-- O site chama ao voltar do Discord (com ou sem sessão, para registrar também os erros).
-- p_dados: o que o navegador viu (erro na URL, resposta da API do Discord, aparelho); o resto vem do banco.
create or replace function public.registrar_login(p_dados jsonb)
returns void
language plpgsql security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_ident jsonb;
  v_meta jsonb;
  v_discord text;
  v_usuario text;
  v_nome text;
  v_cad text;
begin
  if p_dados is null or jsonb_typeof(p_dados) <> 'object' or length(p_dados::text) > 30000 then return; end if;
  -- Limite contra abuso: 30 por hora por usuário (sem sessão, 30 por hora no total).
  if (select count(*) from public.login_logs
       where criado_em > now() - interval '1 hour'
         and user_id is not distinct from v_uid) >= 30 then return; end if;
  if v_uid is not null then
    select coalesce(jsonb_agg(jsonb_build_object(
             'provider', i.provider, 'provider_id', i.provider_id, 'criado_em', i.created_at,
             'ultimo_login', i.last_sign_in_at, 'identity_data', i.identity_data - 'email')), '[]'::jsonb)
      into v_ident from auth.identities i where i.user_id = v_uid;
    select u.raw_user_meta_data - 'email' into v_meta from auth.users u where u.id = v_uid;
    v_discord := public._discord_id();
    select i.identity_data->>'name', coalesce(i.identity_data->'custom_claims'->>'global_name', i.identity_data->>'full_name')
      into v_usuario, v_nome
      from auth.identities i where i.user_id = v_uid and i.provider = 'discord' limit 1;
    select coalesce(v.nome_discord, v.nome) || case when v.ativo then '' else ' (desativado)' end
      into v_cad from public.vendedores v where v.discord_id = v_discord;
  end if;
  insert into public.login_logs (user_id, discord_id, discord_usuario, discord_nome, cadastro, erro, dados)
  values (v_uid, v_discord, v_usuario, v_nome, v_cad,
          left(coalesce(p_dados->'erro_url'->>'error_description', p_dados->'erro_url'->>'error'), 300),
          p_dados || jsonb_build_object('supabase_identidades', v_ident, 'supabase_user_metadata', v_meta));
end;
$$;

-- Últimos logs de login (só a liderança).
create or replace function public.logs_login(p_limite int default 100)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public._e_lider() then raise exception 'permission denied'; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(l) order by l.criado_em desc)
    from (select * from public.login_logs order by criado_em desc limit least(greatest(coalesce(p_limite, 100), 1), 500)) l
  ), '[]'::jsonb);
end;
$$;

-- -----------------------------------------------------------------------------
-- Permissões de execução das funções
-- -----------------------------------------------------------------------------

-- -----------------------------------------------------------------------------
-- Prints das vendas: na confirmação, o vendedor cola o print da venda; depois de registrar, a imagem vai
-- para o Storage (bucket "prints", link público para o Discord mostrar) e é publicada no canal do webhook
-- configurado no painel (aba Discord).
-- -----------------------------------------------------------------------------
alter table public.configuracoes add column if not exists webhook_prints text;
alter table public.vendas add column if not exists print text;  -- caminho no bucket "prints"

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('prints', 'prints', true, 5242880, array['image/png', 'image/jpeg', 'image/webp'])
on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;
-- Abre por link direto, mas ninguém lista o bucket; só quem registra vendas envia (sem trocar nem apagar).
drop policy if exists prints_enviar on storage.objects;
create policy prints_enviar on storage.objects for insert to authenticated
  with check (bucket_id = 'prints' and public.tem_permissao('registrar_venda'));

-- O canal de prints está configurado? (a calculadora só mostra o campo do print se estiver)
create or replace function public.prints_ativo()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select coalesce((select webhook_prints from public.configuracoes where id = 1), '') <> '';
$$;

-- Publica o print de uma venda que o próprio vendedor acabou de registrar (até 1 hora depois).
-- p_caminho: "<id da venda>.png" (ou .jpg/.webp), já enviado ao bucket "prints".
create or replace function public.enviar_print_venda(p_venda_id uuid, p_caminho text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v public.vendas;
  v_vendedor public.vendedores;
  v_discord text;
  v_url text;
  v_corpo jsonb;
begin
  v_vendedor := public._exigir_vendedor();
  select * into c from public.configuracoes where id = 1;
  if coalesce(c.webhook_prints, '') = '' then raise exception 'O canal dos prints não está configurado no painel.'; end if;
  select * into v from public.vendas where id = p_venda_id for update;
  if v.id is null or v.vendedor_id <> v_vendedor.id then raise exception 'Venda não encontrada.'; end if;
  if v.print is not null then raise exception 'O print desta venda já foi enviado.'; end if;
  if v.criado_em < now() - interval '1 hour' then raise exception 'O print só pode ser enviado logo depois de registrar a venda.'; end if;
  if p_caminho !~ ('^' || p_venda_id::text || '\.(png|jpe?g|webp)$') then raise exception 'Arquivo do print inválido.'; end if;
  if not exists (select 1 from storage.objects where bucket_id = 'prints' and name = p_caminho) then
    raise exception 'O print não foi encontrado. Tente de novo.';
  end if;

  update public.vendas set print = p_caminho where id = v.id;
  v_url := rtrim(c.supabase_url, '/') || '/storage/v1/object/public/prints/' || p_caminho;
  select discord_id into v_discord from public.vendedores where id = v.vendedor_id;

  v_corpo := jsonb_build_object(
    'username', c.nome_organizacao || ' — Prints',
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb),
    'embeds', jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
      'title', '📸 Venda #' || v.numero,
      'color', case when v.com_parceria then 3447003 else 2001125 end,
      'fields', jsonb_build_array(
        jsonb_build_object('name', '👤 Vendedor', 'value', v.vendedor_nome, 'inline', true),
        jsonb_build_object('name', '🏷️ Tipo de venda', 'value', case when v.com_parceria then '🤝 Parceria' else '🛣️ Pista' end, 'inline', true),
        jsonb_build_object('name', 'Total', 'value', '**' || public._formatar_valor(v.total) || '**', 'inline', true))
        || case when coalesce(v.cliente, '') <> '' then jsonb_build_array(jsonb_build_object('name', '🧍 Cliente', 'value', v.cliente, 'inline', true)) else '[]'::jsonb end,
      'image', jsonb_build_object('url', v_url),
      'footer', jsonb_build_object('text', 'Calculadora ' || c.nome_organizacao, 'icon_url', public._url_imagem('img/logo.png')),
      'timestamp', to_char(v.criado_em at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
    )))
  );
  if v_discord is not null then
    v_corpo := v_corpo || jsonb_build_object('content', '||<@' || v_discord || '>||',
      'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb, 'users', jsonb_build_array(v_discord)));
  end if;
  perform net.http_post(url := c.webhook_prints, body := v_corpo);
end;
$$;

revoke execute on all functions in schema public from public, anon, authenticated;

grant execute on function public.is_admin() to anon, authenticated;
grant execute on function public._e_lider() to authenticated;
grant execute on function public.tem_permissao(text) to authenticated;
grant execute on function public.meu_perfil() to authenticated;
grant execute on function public.registrar_login(jsonb) to anon, authenticated;
grant execute on function public.logs_login(int) to authenticated;
grant execute on function public.registrar_venda(jsonb, uuid, text, text) to authenticated;
grant execute on function public.prints_ativo() to authenticated;
grant execute on function public.enviar_print_venda(uuid, text) to authenticated;
grant execute on function public.minha_semana() to authenticated;
grant execute on function public.ranking_vendedores(date, date) to authenticated;
grant execute on function public.salvar_vendedor(uuid, text, text, boolean, boolean, uuid, text) to authenticated;
grant execute on function public.solicitar_cadastro(text, text, text) to authenticated;
grant execute on function public.aprovar_cadastro(uuid, uuid, text, text) to authenticated;
grant execute on function public.recusar_cadastro(uuid, text) to authenticated;
grant execute on function public.codigo_acesso_info(uuid) to authenticated;
grant execute on function public.gerar_codigo_acesso(uuid) to authenticated;
grant execute on function public.revogar_acessos_codigo(uuid) to authenticated;
grant execute on function public.resgatar_codigo_acesso(text) to authenticated;
grant execute on function public.relatorio_periodo(date, date) to authenticated;
grant execute on function public.enviar_relatorio_discord(date) to authenticated;
grant execute on function public.registrar_pagamento(text, date, text) to authenticated;
grant execute on function public.encerrar_parceria(uuid, text) to authenticated;
grant execute on function public.cancelar_venda(uuid, text) to authenticated;
grant execute on function public.reativar_venda(uuid) to authenticated;
grant execute on function public.reativar_parceria(uuid) to authenticated;
grant execute on function public.perfil_parceria(uuid) to authenticated;
grant execute on function public.testar_webhook(text) to authenticated;
grant execute on function public.salvar_token_bot(text) to authenticated;
grant execute on function public.discord_status() to authenticated;
grant execute on function public.discord_buscar_nomes(uuid) to authenticated;
grant execute on function public.discord_aplicar_nomes() to authenticated;
grant execute on function public.atualizar_meu_discord() to authenticated;
grant execute on function public.minhas_novidades(boolean) to authenticated;
grant execute on function public.marcar_novidades_vistas() to authenticated;
grant execute on function public.novidades_pendentes() to authenticated;
grant execute on function public.refazer_venda(uuid) to authenticated;
grant execute on function public.emojis_atualizar() to authenticated;
grant execute on function public.decidir_novidades(bigint[], boolean, text) to authenticated;
grant execute on function public.enviar_notificacao(text, text, text, text) to authenticated;
revoke execute on function public._novidade(text, text, text) from public, anon, authenticated;
grant execute on function public.salvar_meu_id_pagamento(text) to authenticated;
grant execute on function public.vendas_por_parceria(date, date) to authenticated;
grant execute on function public.vendas_filtros() to authenticated;
grant execute on function public.enviar_relatorio_simulado() to authenticated;
grant execute on function public.forum_sincronizar_agora() to authenticated;
grant execute on function public.forum_atualizar() to authenticated;
grant execute on function public.forum_status() to authenticated;
grant execute on function public.bot_aparencia() to authenticated;
grant execute on function public.bot_aparencia_salvar(text, text, boolean) to authenticated;

-- -----------------------------------------------------------------------------
-- Expurgo (aba DEV do painel): apaga de vez o que for marcado. Produtos, usuários, perfis e
-- configurações nunca saem por aqui.
--   vendas       → vendas e itens (o ranking é calculado das vendas) e os prints no Storage
--   pagamentos   → pagamentos das comissões semanais
--   parcerias    → parcerias, histórico e imagens no Storage (o fórum do Discord apaga os posts sozinho)
--   novidades    → todas as novidades / notificações
--   logs_login   → logs de login
--   solicitacoes → pedidos de cadastro (pendentes e recusados)
-- Os arquivos do Storage não podem ser apagados por SQL: a função devolve os caminhos e o painel
-- apaga pela API do Storage (política abaixo, só para o DEV).
-- -----------------------------------------------------------------------------
create or replace function public._expurgo_itens()
returns text[]
language sql immutable
as $$ select array['vendas', 'pagamentos', 'parcerias', 'novidades', 'logs_login', 'solicitacoes', 'lavagens', 'mochilas', 'acoes', 'metas_p1']; $$;

create or replace function public.expurgo_contagens()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public._e_dev() then raise exception 'Só o DEV pode fazer o expurgo.'; end if;
  return jsonb_build_object(
    'vendas', (select count(*) from public.vendas),
    'pagamentos', (select count(*) from public.pagamentos),
    'parcerias', (select count(*) from public.parcerias),
    'novidades', (select count(*) from public.novidades),
    'logs_login', (select count(*) from public.login_logs),
    'solicitacoes', (select count(*) from public.solicitacoes_cadastro),
    'lavagens', (select count(*) from public.lavagens),
    'mochilas', (select count(*) from public.mochilas),
    'acoes', (select count(*) from public.acoes),
    'metas_p1', (select count(*) from public.metas_p1) + (select count(*) from public.p1_retiradas),
    'prints', (select count(*) from storage.objects where bucket_id = 'prints'),
    'imagens_parcerias', (select count(*) from storage.objects where bucket_id = 'parcerias'));
end;
$$;

create or replace function public.expurgar(p_itens text[], p_confirmacao text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_itens text[] := coalesce(p_itens, '{}');
  v_apagados jsonb := '{}';
  v_arquivos jsonb := '{}';
  n bigint;
begin
  if not public._e_dev() then raise exception 'Só o DEV pode fazer o expurgo.'; end if;
  if coalesce(p_confirmacao, '') <> 'APAGAR' then raise exception 'Digite APAGAR para confirmar o expurgo.'; end if;
  if cardinality(v_itens) = 0 then raise exception 'Marque o que deve ser apagado.'; end if;
  if not v_itens <@ public._expurgo_itens() then raise exception 'Item de expurgo inválido.'; end if;

  if 'vendas' = any (v_itens) then
    v_arquivos := v_arquivos || jsonb_build_object('prints', coalesce((
      select jsonb_agg(o.name) from storage.objects o where o.bucket_id = 'prints'), '[]'::jsonb));
    delete from public.venda_itens where true;
    delete from public.vendas where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('vendas', n);
  end if;

  if 'pagamentos' = any (v_itens) then
    delete from public.pagamentos where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('pagamentos', n);
    delete from public.novidades where tipo = 'pagamento';
  end if;

  if 'parcerias' = any (v_itens) then
    v_arquivos := v_arquivos || jsonb_build_object('parcerias', coalesce((
      select jsonb_agg(o.name) from storage.objects o where o.bucket_id = 'parcerias'), '[]'::jsonb));
    delete from public.parcerias where true;  -- histórico sai por cascade; vendas ficam sem parceria
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('parcerias', n);
    delete from public.novidades where tipo = 'parceria';
  end if;

  if 'novidades' = any (v_itens) then
    delete from public.novidades where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('novidades', n);
  end if;

  if 'logs_login' = any (v_itens) then
    delete from public.login_logs where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('logs_login', n);
  end if;

  if 'solicitacoes' = any (v_itens) then
    delete from public.solicitacoes_cadastro where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('solicitacoes', n);
  end if;

  if 'lavagens' = any (v_itens) then
    delete from public.lavagens where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('lavagens', n);
  end if;

  if 'mochilas' = any (v_itens) then
    delete from public.mochilas where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('mochilas', n);
  end if;

  if 'acoes' = any (v_itens) then
    delete from public.acoes where true;
    get diagnostics n = row_count;
    delete from public.acoes_agendadas where true; -- os escalados saem por cascade
    v_apagados := v_apagados || jsonb_build_object('acoes', n);
  end if;

  if 'metas_p1' = any (v_itens) then
    delete from public.metas_p1 where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('metas_p1', n);
    delete from public.p1_retiradas where true;
    get diagnostics n = row_count;
    v_apagados := v_apagados || jsonb_build_object('metas_p1', (v_apagados->>'metas_p1')::bigint + n);
  end if;

  return jsonb_build_object('apagados', v_apagados, 'arquivos', v_arquivos);
end;
$$;

-- O DEV apaga os arquivos devolvidos pelo expurgo (prints e imagens das parcerias).
drop policy if exists expurgo_dev_apagar on storage.objects;
create policy expurgo_dev_apagar on storage.objects for delete to authenticated
  using (bucket_id in ('prints', 'parcerias') and public._e_dev());

revoke execute on function public.expurgo_contagens() from public, anon;
revoke execute on function public.expurgar(text[], text) from public, anon;
grant execute on function public.expurgo_contagens() to authenticated;
grant execute on function public.expurgar(text[], text) to authenticated;

-- -----------------------------------------------------------------------------
-- Máquinas (aba Gestão): máquinas de lavar e impressoras 3D, cada uma com os seus upgrades
-- -----------------------------------------------------------------------------
-- Cada máquina tem os próprios valores (os upgrades mudam velocidade, percentual e quantia):
--   lavagem:    tempo = minutos a cada 10.000 lavados; capacidade = máximo por vez (vazio = sem limite);
--               taxa = percentual da lavagem (% do bruto que a máquina consome).
--   impressora: tempo = segundos por rodada; capacidade = itens por rodada.
-- Uma lavagem / um pedido é dividido em lotes (até a capacidade de cada máquina) entre as máquinas livres: cada lote vai
-- para a máquina que o termina primeiro (as mais rápidas pegam mais). A duração é a da máquina que termina por último e,
-- na lavagem, o custo é a soma do percentual de cada máquina sobre o que ela lavou.
-- Migração (uma vez só): as máquinas e impressoras da gestão antiga (quantidade, máximo e tempo) viram máquinas iguais.
do $$
declare
  v_novo boolean := to_regclass('public.maquinas') is null;
  c public.configuracoes;
  i int;
  v_tempo numeric;
  v_taxa numeric;
begin
  create table if not exists public.maquinas (
    id uuid primary key default gen_random_uuid(),
    tipo text not null check (tipo in ('lavagem', 'impressora')),
    nome text not null check (length(btrim(nome)) between 1 and 40),
    tempo numeric(10, 2) not null check (tempo > 0),
    capacidade numeric(16, 2) check (capacidade is null or capacidade > 0),
    taxa numeric(5, 2) check (taxa is null or (taxa >= 0 and taxa < 100)),
    ordem int not null default 0,
    ativo boolean not null default true,
    criado_em timestamptz not null default now()
  );
  if v_novo then
    select * into c from public.configuracoes where id = 1;
    select minutos_por_10mil, taxa_maquina into v_tempo, v_taxa from public.produtos
     where servico order by ativo desc, ordem, nome limit 1;
    for i in 1..greatest(coalesce(c.lavagem_maquinas, 1), 1) loop
      insert into public.maquinas (tipo, nome, tempo, capacidade, taxa, ordem)
      values ('lavagem', 'Máquina ' || i, coalesce(v_tempo, 1), c.lavagem_max_maquina, coalesce(v_taxa, 10), i * 10);
    end loop;
    for i in 1..greatest(coalesce(c.fabricacao_impressoras, 1), 1) loop
      insert into public.maquinas (tipo, nome, tempo, capacidade, ordem)
      values ('impressora', 'Impressora ' || i, coalesce(c.fabricacao_segundos, 5), coalesce(c.fabricacao_max_impressora, 5), i * 10);
    end loop;
  end if;
end $$;

-- Melhorias da impressora por categoria de produto: {"Mochilas": {"tempo": 4, "capacidade": 10}}. O que não estiver
-- informado (a categoria toda ou um dos dois valores) usa o tempo e a capacidade padrão da impressora.
alter table public.maquinas add column if not exists melhorias jsonb not null default '{}'::jsonb;

-- Leitura: qualquer usuário logado (calculadora e página Fabricação mostram tempo e custo). Gravação: só o líder.
alter table public.maquinas enable row level security;
revoke all on public.maquinas from anon, authenticated;
grant select, insert, update, delete on public.maquinas to authenticated;
drop policy if exists maquinas_leitura on public.maquinas;
create policy maquinas_leitura on public.maquinas for select to authenticated using (true);
drop policy if exists maquinas_lider on public.maquinas;
create policy maquinas_lider on public.maquinas for all to authenticated
  using (public._e_lider()) with check (public._e_lider());

-- Confere os valores de cada tipo: a lavagem precisa do percentual; a impressora, de itens inteiros por rodada.
create or replace function public._maquina_antes()
returns trigger
language plpgsql
as $$
declare
  r record;
  v_campo text;
begin
  new.nome := regexp_replace(btrim(coalesce(new.nome, '')), '\s+', ' ', 'g');
  if new.tipo = 'lavagem' then
    if new.taxa is null then raise exception 'Informe o percentual da lavagem da máquina %.', new.nome; end if;
    new.melhorias := '{}';
  else
    new.taxa := null;
    if new.capacidade is null or new.capacidade <> trunc(new.capacidade) then
      raise exception 'Informe quantos itens a impressora % faz por rodada (número inteiro).', new.nome;
    end if;
    if new.tempo <> trunc(new.tempo) then raise exception 'O tempo da impressora % é em segundos inteiros.', new.nome; end if;
    new.melhorias := coalesce(new.melhorias, '{}');
    if jsonb_typeof(new.melhorias) <> 'object' then raise exception 'Melhorias inválidas na impressora %.', new.nome; end if;
    for r in select key, value from jsonb_each(new.melhorias) loop
      if jsonb_typeof(r.value) <> 'object' then raise exception 'Melhoria inválida em % (impressora %).', r.key, new.nome; end if;
      foreach v_campo in array array['tempo', 'capacidade'] loop
        if r.value ? v_campo and coalesce(r.value->>v_campo, '') !~ '^[1-9][0-9]{0,6}$' then
          raise exception 'Impressora %, %: use números inteiros maiores que zero.', new.nome, r.key;
        end if;
      end loop;
    end loop;
  end if;
  return new;
end;
$$;
drop trigger if exists maquina_antes on public.maquinas;
create trigger maquina_antes before insert or update on public.maquinas
  for each row execute function public._maquina_antes();

-- Plano de uma lavagem (p_tipo 'lavagem', p_total = valor) ou pedido ('impressora', p_total = itens) nas máquinas p_ids
-- (nulo = todas as ativas do tipo). Devolve {duracao (min na lavagem, s na impressora), lotes, taxa (% efetivo da lavagem),
-- maquinas: [{id, nome, quantidade, duracao}]}, ou nulo sem máquinas. A mesma conta está em js/lavagem-form.js (BD.planoMaquinas).
-- p_categoria: categoria do produto do pedido (a impressora usa a melhoria dela para essa categoria, se houver).
drop function if exists public._plano_maquinas(text, numeric, uuid[]);
create or replace function public._plano_maquinas(p_tipo text, p_total numeric, p_ids uuid[] default null, p_categoria text default null)
returns jsonb
language plpgsql stable
set search_path = public
as $$
declare
  m record;
  n int := 0;
  v_id uuid[] := '{}';
  v_nome text[] := '{}';
  v_tempo numeric[] := '{}';
  v_cap numeric[] := '{}';
  v_taxa numeric[] := '{}';
  v_t numeric[] := '{}';
  v_aloc numeric[] := '{}';
  v_rest numeric := greatest(coalesce(p_total, 0), 0);
  v_lotes int := 0;
  v_taxa_ok boolean := true;
  v_r numeric := 0;
  v_somacap numeric := 0;
  v_ct numeric;
  v_k numeric;
  v_q numeric;
  v_fim numeric;
  v_best int;
  v_best_fim numeric;
  v_custo numeric := 0;
  v_dur numeric := 0;
  v_lista jsonb := '[]';
  i int;
begin
  for m in select * from public.maquinas
           where tipo = p_tipo and ativo and (p_ids is null or id = any (p_ids)) order by ordem, nome, id loop
    n := n + 1;
    v_id[n] := m.id; v_nome[n] := m.nome; v_taxa[n] := m.taxa;
    v_tempo[n] := coalesce((m.melhorias->p_categoria->>'tempo')::numeric, m.tempo);
    v_cap[n] := coalesce((m.melhorias->p_categoria->>'capacidade')::numeric, m.capacidade);
    v_t[n] := 0; v_aloc[n] := 0;
  end loop;
  if n = 0 then return null; end if;

  -- Pedidos grandes: adianta as rodadas cheias que certamente cabem (o resto vai lote a lote).
  for i in 1..n loop
    if v_cap[i] is not null then
      v_ct := case when p_tipo = 'lavagem' then v_cap[i] / 10000 * v_tempo[i] else v_tempo[i] end;
      v_r := v_r + v_cap[i] / v_ct;
      v_somacap := v_somacap + v_cap[i];
    end if;
  end loop;
  if v_r > 0 and v_rest / v_somacap > 50 then
    for i in 1..n loop
      if v_cap[i] is not null then
        v_ct := case when p_tipo = 'lavagem' then v_cap[i] / 10000 * v_tempo[i] else v_tempo[i] end;
        v_k := greatest(floor(v_rest / v_r / v_ct) - 1, 0);
        v_t[i] := v_k * v_ct; v_aloc[i] := v_k * v_cap[i]; v_lotes := v_lotes + v_k::int;
      end if;
    end loop;
    for i in 1..n loop v_rest := v_rest - v_aloc[i]; end loop;
  end if;

  -- Cada lote vai para a máquina que o termina primeiro.
  while v_rest > 0 loop
    v_best := null;
    for i in 1..n loop
      v_q := least(coalesce(v_cap[i], v_rest), v_rest);
      v_fim := v_t[i] + case when p_tipo = 'lavagem' then v_q / 10000 * v_tempo[i] else v_tempo[i] end;
      if v_best is null or v_fim < v_best_fim then v_best := i; v_best_fim := v_fim; end if;
    end loop;
    v_q := least(coalesce(v_cap[v_best], v_rest), v_rest);
    v_t[v_best] := v_best_fim;
    v_aloc[v_best] := v_aloc[v_best] + v_q;
    v_rest := v_rest - v_q;
    v_lotes := v_lotes + 1;
  end loop;

  for i in 1..n loop
    continue when v_aloc[i] <= 0;
    v_dur := greatest(v_dur, v_t[i]);
    if v_taxa[i] is null then v_taxa_ok := false; else v_custo := v_custo + v_aloc[i] * v_taxa[i] / 100; end if;
    v_lista := v_lista || jsonb_build_object('id', v_id[i], 'nome', v_nome[i], 'quantidade', v_aloc[i], 'duracao', round(v_t[i], 2));
  end loop;
  return jsonb_build_object('duracao', round(v_dur, 2), 'lotes', greatest(v_lotes, 1), 'maquinas', v_lista,
    'taxa', case when p_tipo = 'lavagem' and v_taxa_ok and p_total > 0 then v_custo / p_total * 100 end);
end;
$$;
revoke execute on function public._plano_maquinas(text, numeric, uuid[], text) from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- Fila de lavagem
-- -----------------------------------------------------------------------------
-- A lavagem demora (minutos a cada 10.000 no cadastro do serviço), então o dinheiro de cada cliente entra numa fila:
-- nome, contato, ID e valor do cliente, pista ou parceria. A conta (lavagem, secagem, cliente e organização) é a do
-- serviço escolhido, gravada no agendamento (refeita ao editar). Etapas: na fila → lavando → secando (rota) →
-- concluída; ou cancelada, com o motivo.
-- Permissões: ver_lavagens (página Lavagens), agendar_lavagem (calculadora e página) e gerenciar_lavagens
-- (editar, mudar a ordem, avançar as etapas e cancelar).
-- Migração (uma vez só, quando a tabela ainda não existe): quem realiza vendas passa a ver a fila e agendar.
do $$
begin
  if to_regclass('public.lavagens') is null then
    update public.perfis set permissoes = permissoes || array['ver_lavagens', 'agendar_lavagem']
     where 'registrar_venda' = any (permissoes) and not ('ver_lavagens' = any (permissoes));
  end if;
end $$;

create table if not exists public.lavagens (
  id uuid primary key default gen_random_uuid(),
  numero bigint generated always as identity,
  produto_id uuid references public.produtos (id) on delete set null,
  produto_nome text not null,
  nome text not null check (length(nome) between 2 and 60),
  contato text check (contato is null or length(contato) between 1 and 60),
  id_cliente text not null check (length(id_cliente) between 1 and 30),
  valor numeric(16, 2) not null check (valor > 0),
  com_parceria boolean not null default false,
  parceria_id uuid references public.parcerias (id) on delete set null,
  parceria_nome text,
  observacao text check (observacao is null or length(observacao) <= 300),
  taxa_lavagem numeric(5, 2),
  taxa_secagem numeric(5, 2),
  taxa_cliente numeric(5, 2),
  valor_lavagem numeric(16, 2),
  valor_secagem numeric(16, 2),
  valor_organizacao numeric(16, 2),
  valor_cliente numeric(16, 2),
  minutos numeric(14, 2),
  status text not null default 'fila' check (status in ('fila', 'lavando', 'secando', 'concluida', 'cancelada')),
  posicao bigint not null default 0,
  venda_id uuid references public.vendas (id) on delete set null,
  venda_numero bigint,
  criado_por_id uuid references public.vendedores (id) on delete set null,
  criado_por_nome text,
  criado_em timestamptz not null default now(),
  iniciada_em timestamptz,
  secagem_em timestamptz,
  concluida_em timestamptz,
  cancelada_em timestamptz,
  cancelada_motivo text,
  atualizado_por text,
  atualizado_em timestamptz
);
create index if not exists lavagens_status_idx on public.lavagens (status, posicao);
-- Lavagens ainda sem venda com centavos (conta antiga): refaz com os valores inteiros (a mensagem do Discord é atualizada).
do $$
begin
  if to_regprocedure('public._calculo_servico(numeric, numeric, numeric, numeric, boolean)') is not null
     and exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'lavagens' and column_name = 'discord_ok') then
    update public.lavagens l set valor_lavagem = s.valor_maquina, valor_secagem = s.valor_secagem,
      valor_organizacao = s.valor_organizacao, valor_cliente = s.valor_cliente, discord_ok = false
    from public.lavagens x cross join lateral public._calculo_servico(x.valor, x.taxa_lavagem, x.taxa_secagem, x.taxa_cliente) s
    where x.id = l.id and l.venda_id is null
      and (l.valor_lavagem <> trunc(l.valor_lavagem) or l.valor_secagem <> trunc(l.valor_secagem)
           or l.valor_cliente <> trunc(l.valor_cliente) or l.valor_organizacao <> trunc(l.valor_organizacao));
  end if;
end $$;
-- Contato do cliente é opcional.
alter table public.lavagens alter column contato drop not null;
alter table public.lavagens drop constraint if exists lavagens_contato_check;
alter table public.lavagens add constraint lavagens_contato_check check (contato is null or length(contato) between 1 and 60);

-- Leitura: quem vê a página Lavagens. Gravação: só pelas funções abaixo.
alter table public.lavagens enable row level security;
revoke all on public.lavagens from anon, authenticated;
grant select on public.lavagens to authenticated;
drop policy if exists lavagens_leitura on public.lavagens;
create policy lavagens_leitura on public.lavagens for select to authenticated
  using (public.tem_permissao('ver_lavagens'));

-- Canal da fila de lavagem no Discord: cada lavagem vira uma mensagem no webhook (configurado na aba DEV), editada a
-- cada mudança (posição na fila, etapa, valores, conclusão ou cancelamento). O envio é feito na hora de cada ação e
-- repetido a cada minuto pelo agendamento (Discord fora do ar, limite de envios). Usa a extensão http (o pg_net não faz PATCH).
alter table public.lavagens add column if not exists discord_msg_id text;
alter table public.lavagens add column if not exists discord_hash text;
alter table public.lavagens add column if not exists discord_ok boolean not null default false;
-- Lotes: valor ÷ máximo por máquina (gravado ao agendar/editar); máquinas: quantas a lavagem ocupa (ao iniciar).
alter table public.lavagens add column if not exists lotes int;
-- Alvejante (matéria-prima) que a lavagem gasta, pelo cadastro do serviço ao agendar/editar.
alter table public.lavagens add column if not exists alvejante int;
alter table public.lavagens add column if not exists alvejante_nome text;
-- Materiais que a lavagem gasta (craft do serviço × unidades do valor, ao agendar/editar): [{"material", "quantidade"}].
alter table public.lavagens add column if not exists materiais jsonb not null default '[]';
-- Lavagens abertas sem materiais: calcula pelo craft atual do serviço.
update public.lavagens l
   set materiais = public._craft_total(p.craft, round(l.valor / nullif(case when l.com_parceria and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end, 0)))
  from public.produtos p
 where p.id = l.produto_id and l.status in ('fila', 'lavando') and l.materiais = '[]'::jsonb
   and jsonb_array_length(coalesce(p.craft, '[]'::jsonb)) > 0;
alter table public.lavagens add column if not exists maquinas int;
-- Máquinas que a lavagem ocupa (ao iniciar). A partir delas, "minutos" é a duração com as máquinas (antes era o tempo
-- numa máquina só, dividido depois pelas máquinas). Migração (uma vez só): converte os minutos das abertas e as em
-- andamento passam a ocupar as primeiras máquinas livres.
do $$
declare
  r record;
  v_livres uuid[];
  v_total int := greatest(coalesce((select lavagem_maquinas from public.configuracoes where id = 1), 1), 1);
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'lavagens' and column_name = 'maquinas_ids') then
    alter table public.lavagens add column maquinas_ids uuid[];
    for r in select * from public.lavagens where status in ('fila', 'lavando', 'secando') order by iniciada_em nulls last, posicao loop
      if r.minutos is not null then
        update public.lavagens set minutos = round(r.minutos / greatest(coalesce(r.lotes, 1), 1)
          * ceil(greatest(coalesce(r.lotes, 1), 1)::numeric / greatest(least(coalesce(r.maquinas, least(coalesce(r.lotes, 1), v_total)), greatest(coalesce(r.lotes, 1), 1)), 1)), 2)
        where id = r.id;
      end if;
      if r.status in ('lavando', 'secando') then
        select coalesce(array_agg(id order by ordem, nome, id), '{}') into v_livres from (
          select m.id, m.ordem, m.nome from public.maquinas m
          where m.tipo = 'lavagem' and m.ativo
            and not exists (select 1 from public.lavagens l where m.id = any (coalesce(l.maquinas_ids, '{}')))
          order by m.ordem, m.nome, m.id limit greatest(coalesce(r.maquinas, 1), 1)) x;
        update public.lavagens set maquinas_ids = v_livres, maquinas = cardinality(v_livres) where id = r.id;
      end if;
    end loop;
  end if;
end $$;
-- Lavagem para membro: o membro paga o percentual da Gestão (no mínimo o custo) e a venda não tem comissão.
alter table public.lavagens add column if not exists membro boolean not null default false;
-- O membro é escolhido na lista do Discord (obrigatório ao agendar ou editar); nulo só nas lavagens antigas.
alter table public.lavagens add column if not exists membro_discord_id text;
-- Percentual de membro da Gestão gravado ao agendar ou editar (nulo = lavagem antiga, só o custo). taxa_cliente é a taxa
-- efetiva: este percentual ou o custo, o que for maior.
alter table public.lavagens add column if not exists taxa_membro numeric(5, 2);
-- Pagamento antecipado: o valor do cliente sai do caixa da organização antes de a lavagem terminar; ao concluir,
-- deposita-se no painel a parte da organização + a do cliente, de uma vez. A fila mostra PAGO.
alter table public.lavagens add column if not exists pago_antecipado boolean not null default false;
alter table public.lavagens add column if not exists pago_em timestamptz;
alter table public.lavagens add column if not exists pago_por text;

-- Dinheiro sujo de uma entrada de P1: entra na fila sozinho, como lavagem de membro. Não é venda: a baixa é a conclusão, e todo
-- o dinheiro limpo vai para o painel. meta_p1_numero marca essas lavagens (continua mesmo se a entrada for excluída).
alter table public.lavagens add column if not exists meta_p1_id uuid references public.metas_p1 (id) on delete set null;
alter table public.lavagens add column if not exists meta_p1_numero bigint;
create index if not exists lavagens_meta_p1_idx on public.lavagens (meta_p1_id) where meta_p1_id is not null;

-- Máquinas de lavagem ativas (com os valores de cada uma) e o percentual de membro, para as páginas.
create or replace function public.lavagem_config()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object('maquinas', count(*), 'lista', coalesce(jsonb_agg(jsonb_build_object(
           'id', m.id, 'nome', m.nome, 'tempo', m.tempo, 'capacidade', m.capacidade, 'taxa', m.taxa) order by m.ordem, m.nome, m.id), '[]'::jsonb),
         'percentual_membro', coalesce((select percentual_membro from public.configuracoes where id = 1), 0))
  from public.maquinas m where m.tipo = 'lavagem' and m.ativo;
$$;
revoke execute on function public.lavagem_config() from public, anon;
grant execute on function public.lavagem_config() to authenticated;

-- Lotes de uma lavagem pelo plano com todas as máquinas (sem máquinas, 1).
create or replace function public._lavagem_lotes(p_valor numeric)
returns int
language sql stable
set search_path = public
as $$
  select greatest(1, coalesce((public._plano_maquinas('lavagem', p_valor)->>'lotes')::int, 1));
$$;

-- Duração (min) de uma lavagem: o tempo total (numa máquina) dividido em lotes iguais, rodando em p_maquinas ao mesmo tempo.
create or replace function public._lavagem_duracao(p_minutos numeric, p_lotes int, p_maquinas int)
returns numeric
language sql immutable
as $$
  select coalesce(p_minutos, 0) / greatest(coalesce(p_lotes, 1), 1)
         * ceil(greatest(coalesce(p_lotes, 1), 1)::numeric / greatest(least(coalesce(p_maquinas, 1), greatest(coalesce(p_lotes, 1), 1)), 1));
$$;

-- Máquinas livres agora (cada lavagem em andamento ocupa as suas), na ordem do cadastro.
drop function if exists public._lavagem_maquinas_livres(uuid);
create or replace function public._lavagem_maquinas_livres(p_exceto uuid default null)
returns uuid[]
language sql stable
set search_path = public
as $$
  select coalesce(array_agg(m.id order by m.ordem, m.nome, m.id), '{}')
  from public.maquinas m
  where m.tipo = 'lavagem' and m.ativo
    and not exists (select 1 from public.lavagens l where l.status in ('lavando', 'secando')
                    and l.id is distinct from p_exceto and m.id = any (coalesce(l.maquinas_ids, '{}')));
$$;

-- Lavagem na fila (ou voltando para ela): estimativa com todas as máquinas (tempo, lotes e percentual da lavagem) e a
-- conta refeita. Ao iniciar, a conta é refeita com as máquinas livres que ela ocupa.
create or replace function public._lavagem_aplicar_plano(p_id uuid, p_ids uuid[] default null)
returns jsonb
language plpgsql volatile
set search_path = public
as $$
declare
  l public.lavagens;
  v_plano jsonb;
  v_taxa numeric;
  s record;
begin
  select * into l from public.lavagens where id = p_id;
  v_plano := public._plano_maquinas('lavagem', l.valor, p_ids);
  if v_plano is null then return null; end if;
  v_taxa := coalesce((v_plano->>'taxa')::numeric, l.taxa_lavagem);
  select * into s from public._calculo_servico(l.valor, v_taxa, l.taxa_secagem, case when l.membro then coalesce(l.taxa_membro, 0) else l.taxa_cliente end, l.membro);
  update public.lavagens set
    minutos = (v_plano->>'duracao')::numeric, lotes = (v_plano->>'lotes')::int,
    taxa_cliente = case when l.membro then greatest(coalesce(l.taxa_membro, 0), public._taxa_custo(l.valor, s.valor_maquina, s.valor_secagem)) else taxa_cliente end,
    taxa_lavagem = round(v_taxa, 2), valor_lavagem = s.valor_maquina, valor_secagem = s.valor_secagem,
    valor_organizacao = s.valor_organizacao, valor_cliente = s.valor_cliente
  where id = p_id;
  return v_plano;
end;
$$;

set check_function_bodies = off;
create or replace function public._webhook_api(p_metodo text, p_url text, p_corpo jsonb default null)
returns table (status int, corpo jsonb)
language plpgsql volatile security definer
set search_path = public, extensions
as $$
declare
  v_resp extensions.http_response;
  v_corpo jsonb;
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '4000');
  v_resp := extensions.http((
    p_metodo, p_url,
    array[extensions.http_header('User-Agent', 'BlueDragonsCalc (supabase, 1.0)')],
    'application/json',
    case when p_corpo is null then null else p_corpo::text end
  )::extensions.http_request);
  begin
    v_corpo := nullif(v_resp.content, '')::jsonb;
  exception when others then
    v_corpo := jsonb_build_object('message', left(v_resp.content, 200));
  end;
  return query select v_resp.status, v_corpo;
end;
$$;
reset check_function_bodies;

-- Mensagem de uma lavagem. p_posicao: lugar na fila; p_inicio / p_fim: previsão (nulos quando não dá para prever).
-- Layout: cliente e situação no topo; a conta alinhada num bloco; depositar no painel e devolver ao cliente em destaque.
drop function if exists public._lavagem_discord_corpo(public.lavagens, int, timestamptz, timestamptz);
create or replace function public._lavagem_discord_corpo(l public.lavagens, p_posicao int, p_inicio timestamptz, p_fim timestamptz, p_maquinas int default null)
returns jsonb
language plpgsql stable
set search_path = public
as $$
declare
  v_etapa text;
  v_cor int;
  v_situacao text;
  v_tempo text;
  ts text;
  pct text;
  t_ini text;
  t_fim text;
  v_lotes int;
  v_maq int;
  v_dur numeric;
begin
  v_etapa := case l.status when 'fila' then '⏳ Na fila' when 'lavando' then '🫧 Lavando' when 'secando' then '🫧 Lavando'
                           when 'concluida' then '✅ Concluída' else '✖ Cancelada' end;
  v_cor := case l.status when 'fila' then 15774258 when 'lavando' then 3137791 when 'secando' then 3137791
                         when 'concluida' then 3066993 else 16735086 end;
  -- Duração com as máquinas (as que ocupa, se já começou; na fila, a da previsão com as que estarão livres) e os lotes.
  v_lotes := coalesce(l.lotes, public._lavagem_lotes(l.valor));
  v_maq := case when l.status in ('lavando', 'secando') then coalesce(l.maquinas, 1)
                else coalesce(p_maquinas, jsonb_array_length(public._plano_maquinas('lavagem', l.valor)->'maquinas'), 1) end;
  v_dur := case when l.status = 'fila' and p_inicio is not null and p_fim is not null
                then extract(epoch from p_fim - p_inicio) / 60 else l.minutos end;
  v_tempo := case when coalesce(l.minutos, 0) <= 0 then '—'
                  when v_dur >= 60 then floor(v_dur / 60)::int || ' h ' || lpad((ceil(v_dur)::int % 60)::text, 2, '0') || ' min'
                  else ceil(v_dur)::int || ' min' end
             || case when v_lotes > 1 then E'\n' || v_lotes || ' lotes · ' || v_maq || ' máquina' || case when v_maq > 1 then 's' else '' end else '' end;
  t_ini := '<t:' || extract(epoch from p_inicio)::bigint || ':t>';
  t_fim := '<t:' || extract(epoch from p_fim)::bigint || ':t>';
  v_situacao := case l.status
    when 'fila' then '📍 **' || p_posicao || 'º na fila**'
      || case when p_inicio is not null then E'\n🕒 Começa ~' || t_ini || ' · pronta ~' || t_fim else '' end
    when 'lavando' then '🫧 **Lavando** desde <t:' || extract(epoch from l.iniciada_em)::bigint || ':t>'
      || case when p_fim is not null then E'\n🕒 Pronta ~' || t_fim || ' (<t:' || extract(epoch from p_fim)::bigint || ':R>)' else '' end
    when 'secando' then '🫧 **Lavando** desde <t:' || extract(epoch from l.iniciada_em)::bigint || ':t>'
    when 'concluida' then '✅ **Concluída** <t:' || extract(epoch from l.concluida_em)::bigint || ':f>'
      || case when l.meta_p1_numero is not null then E'\n🏦 Baixa dada: deposite o dinheiro limpo no painel'
              else coalesce(E'\n🧾 Venda #' || l.venda_numero, E'\n🧾 Venda ainda não registrada') end
    else '✖ **Cancelada** <t:' || extract(epoch from l.cancelada_em)::bigint || ':f>' || coalesce(E'\n📝 ' || l.cancelada_motivo, '') end;

  pct := case when l.taxa_cliente is null then '' else ' (' || replace(trim_scale(100 - l.taxa_cliente)::text, '.', ',') || '%)' end;

  ts := to_char(l.criado_em at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"');
  return jsonb_build_object(
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb),
    'embeds', jsonb_build_array(jsonb_build_object(
      'title', left('Lavagem #' || l.numero || '  ·  ' || v_etapa, 256),
      'color', v_cor,
      'description', left(
        '👤 **' || l.nome || '**' || E'\n'
        || '🆔 `' || l.id_cliente || '`' || coalesce('  ·  📞 `' || l.contato || '`', '') || E'\n'
        || case when l.meta_p1_numero is not null then '🎯 Entrada de P1 #' || l.meta_p1_numero || coalesce(' — <@' || l.membro_discord_id || '>', '')
                when l.membro then '🐉 Membro' || coalesce(' — <@' || l.membro_discord_id || '>', '') when l.com_parceria then '🤝 Parceria' || coalesce(' — ' || l.parceria_nome, '') else '🛣️ Pista' end
        || case when l.pago_antecipado then E'\n💵 **PAGO** ao cliente (antecipado)' else '' end
        || E'\n\n' || v_situacao, 4000),
      'fields', jsonb_build_array(
        jsonb_build_object('name', '💰 Valor a lavar', 'value', public._formatar_valor(l.valor), 'inline', true),
        jsonb_build_object('name', '💸 Custo', 'value', public._formatar_valor(coalesce(l.valor_lavagem, 0) + coalesce(l.valor_secagem, 0)), 'inline', true),
        jsonb_build_object('name', '⏱ Tempo', 'value', v_tempo, 'inline', true))
        || case when l.meta_p1_numero is not null then jsonb_build_array( -- P1: todo o dinheiro limpo é da organização
             jsonb_build_object('name', '🏦 Depositar no painel', 'value', '**' || public._formatar_valor(l.valor_organizacao + coalesce(l.valor_cliente, 0)) || '**'
               || case when l.valor_organizacao > 0 then E'\n' || public._formatar_valor(l.valor_cliente) || ' da entrada + ' || public._formatar_valor(l.valor_organizacao) || ' da taxa de lavagem' else '' end, 'inline', true))
           else jsonb_build_array(
        jsonb_build_object('name', '🏦 Org (painel)' || case when l.pago_antecipado then ' + cliente' else '' end, 'value',
          '**' || public._formatar_valor(l.valor_organizacao + case when l.pago_antecipado then coalesce(l.valor_cliente, 0) else 0 end) || '**', 'inline', true),
        jsonb_build_object('name', '💵 Cliente' || pct, 'value', case when l.pago_antecipado then '✅ **PAGO** · ' else '**' end
          || public._formatar_valor(l.valor_cliente) || case when l.pago_antecipado then '' else '**' end, 'inline', true)) end
        || case when jsonb_array_length(coalesce(l.materiais, '[]')) > 0
             then jsonb_build_array(jsonb_build_object('name', '🧰 Materiais', 'value', left((select string_agg('**' || public._qtd((m->>'quantidade')::numeric) || '** ' || (m->>'material'), ' · ')
                                                                                      from jsonb_array_elements(l.materiais) m), 1024), 'inline', true))
             when l.alvejante > 0 then jsonb_build_array(jsonb_build_object('name', '🧴 ' || coalesce(l.alvejante_nome, 'Alvejante'), 'value', '**' || l.alvejante || '**', 'inline', true))
             else '[]'::jsonb end
        || case when l.observacao is not null then jsonb_build_array(jsonb_build_object('name', '📝 Observação', 'value', left(l.observacao, 1024))) else '[]'::jsonb end,
      'footer', jsonb_build_object('text', left('Agendada por ' || coalesce(l.criado_por_nome, '—')
                  || coalesce(' · última ação: ' || l.atualizado_por, ''), 2048)),
      'timestamp', ts)));
end;
$$;

-- Posta / edita as mensagens que mudaram (as da fila e em andamento, e as encerradas ainda não atualizadas).
-- Previsão: as máquinas rodam em paralelo; cada lavagem em andamento ocupa as suas até o fim; cada uma da fila,
-- na ordem, começa quando uma máquina fica livre e ocupa uma por lote (até as livres naquele momento).
create or replace function public._lavagens_discord_sincronizar(p_limite int default 30)
returns int
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_url text := nullif(btrim(coalesce((select webhook_lavagens from public.configuracoes where id = 1), '')), '');
  v_base text;
  v_query text;
  r public.lavagens;
  v_corpo jsonb;
  v_hash text;
  v_livre timestamptz[];
  v_ids uuid[];
  v_m int;
  v_usar uuid[];
  v_plano jsonb;
  v_nmaq int;
  v_i int;
  v_pos int := 0;
  v_ini timestamptz;
  v_fim timestamptz;
  s int;
  b jsonb;
  v_n int := 0;
begin
  if v_url is null then return 0; end if;
  v_base := split_part(v_url, '?', 1);
  v_query := nullif(split_part(v_url, '?', 2), '');
  -- Quando cada máquina fica livre (agora, ou no fim da lavagem em andamento que a ocupa).
  select coalesce(array_agg(id order by ordem, nome, id), '{}') into v_ids from public.maquinas where tipo = 'lavagem' and ativo;
  v_m := cardinality(v_ids);
  if v_m > 0 then v_livre := array_fill(now(), array[v_m]); end if;
  for r in select * from public.lavagens where status in ('lavando', 'secando') order by iniciada_em loop
    v_fim := greatest(now(), r.iniciada_em + coalesce(r.minutos, 0) * interval '1 minute');
    for v_i in 1..v_m loop
      if v_ids[v_i] = any (coalesce(r.maquinas_ids, '{}')) then v_livre[v_i] := v_fim; end if;
    end loop;
  end loop;

  for r in
    select * from public.lavagens
    where status in ('fila', 'lavando', 'secando') or not discord_ok
    order by case status when 'lavando' then 0 when 'secando' then 1 when 'fila' then 2 else 3 end, posicao, criado_em
    limit p_limite
  loop
    v_ini := null;
    v_fim := null;
    v_nmaq := null;
    if r.status = 'fila' then
      v_pos := v_pos + 1;
      if v_m > 0 then
        -- Começa quando a primeira máquina fica livre; divide entre as livres nesse momento (plano por máquina).
        select min(x) into v_ini from unnest(v_livre) x;
        v_usar := '{}';
        for v_i in 1..v_m loop
          if v_livre[v_i] <= v_ini then v_usar := v_usar || v_ids[v_i]; end if;
        end loop;
        v_plano := public._plano_maquinas('lavagem', r.valor, v_usar);
        v_nmaq := jsonb_array_length(v_plano->'maquinas');
        v_fim := v_ini + coalesce((v_plano->>'duracao')::numeric, 0) * interval '1 minute';
        for v_i in 1..v_m loop
          if exists (select 1 from jsonb_array_elements(v_plano->'maquinas') e where (e->>'id')::uuid = v_ids[v_i]) then
            v_livre[v_i] := v_fim;
          end if;
        end loop;
      end if;
    elsif r.status in ('lavando', 'secando') and r.minutos > 0 then
      v_fim := r.iniciada_em + r.minutos * interval '1 minute';
    end if;

    -- Encerrada que nunca foi postada (antes de configurar o canal): não posta o histórico.
    if r.status in ('concluida', 'cancelada') and r.discord_msg_id is null then
      update public.lavagens set discord_ok = true where id = r.id;
      continue;
    end if;

    v_corpo := public._lavagem_discord_corpo(r, v_pos, v_ini, v_fim, v_nmaq);
    v_hash := md5(v_corpo::text || v_url);
    if r.discord_hash is not distinct from v_hash then
      if not r.discord_ok then update public.lavagens set discord_ok = true where id = r.id; end if;
      continue;
    end if;

    s := null;
    b := null;
    begin
      if r.discord_msg_id is not null then
        select x.status, x.corpo into s, b
        from public._webhook_api('PATCH', v_base || '/messages/' || r.discord_msg_id || coalesce('?' || v_query, ''), v_corpo) x;
      end if;
      if r.discord_msg_id is null or s = 404 then
        select x.status, x.corpo into s, b
        from public._webhook_api('POST', v_base || '?wait=true' || coalesce('&' || v_query, ''), v_corpo) x;
      end if;
    exception when others then
      return v_n; -- Discord fora do ar: tenta de novo no próximo minuto
    end;

    if s between 200 and 299 then
      update public.lavagens
         set discord_msg_id = coalesce(b->>'id', discord_msg_id), discord_hash = v_hash, discord_ok = true
       where id = r.id;
      v_n := v_n + 1;
    elsif s = 429 then
      return v_n; -- limite do Discord: continua no próximo minuto
    end if;
  end loop;
  return v_n;
end;
$$;

-- Chamada depois de cada ação na fila: um erro no Discord nunca desfaz a ação.
create or replace function public._lavagens_discord_tentar()
returns void
language plpgsql volatile security definer
set search_path = public
as $$
begin
  perform public._lavagens_discord_sincronizar();
exception when others then
  raise warning 'Fila de lavagem no Discord: %', sqlerrm;
end;
$$;

revoke execute on function public._webhook_api(text, text, jsonb) from public, anon, authenticated;
revoke execute on function public._lavagens_discord_sincronizar(int) from public, anon, authenticated;
revoke execute on function public._lavagens_discord_tentar() from public, anon, authenticated;

-- Agenda (p_id nulo, permissão agendar_lavagem) ou edita (permissão gerenciar_lavagens) uma lavagem.
-- p_venda_id: venda da calculadora que originou a lavagem (opcional). p_membro: lavagem para membro (sem parceria).
drop function if exists public.salvar_lavagem(uuid, uuid, text, text, text, numeric, boolean, uuid, text, uuid);
drop function if exists public.salvar_lavagem(uuid, uuid, text, text, text, numeric, boolean, uuid, text, uuid, boolean);
drop function if exists public.salvar_lavagem(uuid, uuid, text, text, text, numeric, boolean, uuid, text, uuid, boolean, boolean);
create or replace function public.salvar_lavagem(
  p_id uuid,
  p_produto_id uuid,
  p_nome text,
  p_contato text,
  p_id_cliente text,
  p_valor numeric,
  p_com_parceria boolean,
  p_parceria_id uuid default null,
  p_observacao text default null,
  p_venda_id uuid default null,
  p_membro boolean default false,
  p_pago_antecipado boolean default null,  -- cliente pago antecipado (null = não muda)
  p_membro_discord_id text default null    -- lavagem para membro: quem é, no Discord (obrigatório; o nome vem de lá)
)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_vendedor public.vendedores;
  p public.produtos;
  l public.lavagens;
  v_parceria public.parcerias;
  v_venda public.vendas;
  v_taxa numeric;
  v_taxa_membro numeric; -- percentual de membro da Gestão (nulo se não for membro)
  v_preco numeric;
  v_valor numeric := round(coalesce(p_valor, 0)); -- dinheiro sem centavos
  v_nome text := left(regexp_replace(btrim(coalesce(p_nome, '')), '\s+', ' ', 'g'), 60);
  v_contato text := nullif(left(regexp_replace(btrim(coalesce(p_contato, '')), '\s+', ' ', 'g'), 60), ''); -- opcional
  v_id_cliente text := left(regexp_replace(btrim(coalesce(p_id_cliente, '')), '\s+', ' ', 'g'), 30);
  v_com boolean := coalesce(p_com_parceria, false);
  v_membro boolean := coalesce(p_membro, false) and not coalesce(p_com_parceria, false);
  v_membro_id text := nullif(btrim(coalesce(p_membro_discord_id, '')), '');
  v_membro_nome text;
  v_plano jsonb;
  v_taxa_lav numeric;
  v_minutos numeric;
  v_lotes int;
  s record;
begin
  v_vendedor := public._exigir_vendedor();
  if p_id is null then
    if not public.tem_permissao('agendar_lavagem') then raise exception 'Seu perfil não agenda lavagens.'; end if;
  else
    if not public.tem_permissao('gerenciar_lavagens') then raise exception 'Seu perfil não edita a fila de lavagem.'; end if;
    select * into l from public.lavagens where id = p_id for update;
    if l.id is null then raise exception 'Lavagem não encontrada.'; end if;
    if l.status in ('concluida', 'cancelada') then raise exception 'Esta lavagem já foi encerrada e não pode ser editada.'; end if;
    if l.meta_p1_numero is not null then raise exception 'Esta lavagem é da entrada de P1 #%. Para corrigir, cancele a entrada e registre de novo.', l.meta_p1_numero; end if;
  end if;

  select * into p from public.produtos where id = p_produto_id and servico;
  if p.id is null or (not p.ativo and p.id is distinct from l.produto_id) then raise exception 'Escolha o serviço de lavagem.'; end if;
  -- Membro: tem de ser alguém do servidor do Discord (ou cadastrado); o nome da lavagem é o dele.
  if v_membro then
    if v_membro_id is null then raise exception 'Selecione o membro do Discord na lista. Se o campo não aparecer, recarregue a página.'; end if;
    v_membro_nome := coalesce(
      (select d.nome from public.discord_membros d where d.discord_id = v_membro_id),
      (select coalesce(v.nome_discord, v.nome) from public.vendedores v where v.discord_id = v_membro_id and v.ativo limit 1),
      case when v_membro_id = l.membro_discord_id then l.nome end);
    if v_membro_nome is null then raise exception 'Membro não encontrado no Discord. Selecione um nome da lista.'; end if;
    v_nome := left(regexp_replace(btrim(v_membro_nome), '\s+', ' ', 'g'), 60);
    if length(v_nome) < 2 then v_nome := v_nome || ' (membro)'; end if;
  else
    v_membro_id := null;
  end if;
  if length(v_nome) < 2 then raise exception 'Informe o nome do cliente.'; end if;
  if v_id_cliente = '' then raise exception 'Informe o ID do cliente.'; end if;
  if v_valor <= 0 then raise exception 'Informe o valor a lavar.'; end if;
  if v_valor > 99999999999999 then raise exception 'Valor muito alto.'; end if;
  if v_com and p_parceria_id is not null then
    select * into v_parceria from public.parcerias where id = p_parceria_id;
    if v_parceria.id is null then raise exception 'Parceria não encontrada.'; end if;
  end if;
  if p_venda_id is not null then
    select * into v_venda from public.vendas where id = p_venda_id;
  end if;

  if v_membro then
    v_taxa_membro := coalesce((select percentual_membro from public.configuracoes where id = 1), 0);
  end if;
  v_taxa := case when v_membro then v_taxa_membro when v_com and p.permite_parceria then p.taxa_parceria else p.taxa_pista end;
  -- preço bruto por unidade (unidades = valor ÷ preço, como na venda): base do craft
  v_preco := case when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end;
  -- Máquinas: estimativa com todas (ou, já lavando, com as que ela ocupa): tempo, lotes e percentual da lavagem.
  -- Sem máquinas cadastradas, vale o percentual e o tempo do cadastro do serviço.
  v_plano := public._plano_maquinas('lavagem', v_valor, case when l.status in ('lavando', 'secando') then l.maquinas_ids end);
  v_taxa_lav := coalesce((v_plano->>'taxa')::numeric, p.taxa_maquina);
  v_minutos := coalesce((v_plano->>'duracao')::numeric, case when p.minutos_por_10mil > 0 then round(v_valor / 10000 * p.minutos_por_10mil, 2) end);
  v_lotes := coalesce((v_plano->>'lotes')::int, 1);
  select * into s from public._calculo_servico(v_valor, v_taxa_lav, p.taxa_secagem, v_taxa, v_membro);
  if v_membro then v_taxa := greatest(v_taxa_membro, public._taxa_custo(v_valor, s.valor_maquina, s.valor_secagem)); end if;

  if p_id is null then
    insert into public.lavagens (produto_id, produto_nome, nome, contato, id_cliente, valor, com_parceria, membro, membro_discord_id, taxa_membro, parceria_id, parceria_nome,
                                 observacao, taxa_lavagem, taxa_secagem, taxa_cliente, valor_lavagem, valor_secagem,
                                 valor_organizacao, valor_cliente, minutos, lotes, materiais, posicao, venda_id, venda_numero, criado_por_id, criado_por_nome)
    values (p.id, p.nome, v_nome, v_contato, v_id_cliente, v_valor, v_com, v_membro, v_membro_id, v_taxa_membro, v_parceria.id, v_parceria.nome,
            nullif(left(btrim(coalesce(p_observacao, '')), 300), ''), round(v_taxa_lav, 2), p.taxa_secagem, v_taxa,
            s.valor_maquina, s.valor_secagem, s.valor_organizacao, s.valor_cliente,
            v_minutos, v_lotes, public._craft_total(p.craft, round(v_valor / nullif(v_preco, 0))),
            coalesce((select max(posicao) from public.lavagens), 0) + 1, v_venda.id, v_venda.numero,
            v_vendedor.id, coalesce(v_vendedor.nome_discord, v_vendedor.nome))
    returning * into l;
  else
    update public.lavagens set
      produto_id = p.id, produto_nome = p.nome, nome = v_nome, contato = v_contato, id_cliente = v_id_cliente, valor = v_valor,
      com_parceria = v_com, membro = v_membro, membro_discord_id = v_membro_id, taxa_membro = v_taxa_membro, parceria_id = v_parceria.id, parceria_nome = v_parceria.nome,
      observacao = nullif(left(btrim(coalesce(p_observacao, '')), 300), ''),
      taxa_lavagem = round(v_taxa_lav, 2), taxa_secagem = p.taxa_secagem, taxa_cliente = v_taxa,
      valor_lavagem = s.valor_maquina, valor_secagem = s.valor_secagem, valor_organizacao = s.valor_organizacao,
      valor_cliente = s.valor_cliente,
      minutos = v_minutos, lotes = v_lotes, materiais = public._craft_total(p.craft, round(v_valor / nullif(v_preco, 0))),
      alvejante = null, alvejante_nome = null,
      atualizado_por = public._nome_logado(), atualizado_em = now(), discord_ok = false
    where id = p_id
    returning * into l;
  end if;
  -- Pagamento antecipado ao cliente (com dinheiro da organização), já no agendamento ou na edição; não depois da venda.
  if p_pago_antecipado is not null and l.venda_id is null and l.pago_antecipado is distinct from p_pago_antecipado then
    update public.lavagens set pago_antecipado = p_pago_antecipado,
      pago_em = case when p_pago_antecipado then now() end,
      pago_por = case when p_pago_antecipado then public._nome_logado() end,
      discord_ok = false
    where id = l.id
    returning * into l;
  end if;
  perform public._lavagens_discord_tentar();

  return jsonb_build_object('id', l.id, 'numero', l.numero,
    'na_frente', (select count(*) from public.lavagens x where x.status in ('fila', 'lavando') and x.id <> l.id
                    and (x.status = 'lavando' or x.posicao < l.posicao)));
end;
$$;

-- Etapas e ordem da fila (permissão gerenciar_lavagens). pagar / despagar: marca (ou desfaz) o pagamento antecipado ao
-- cliente, enquanto a lavagem não tem venda.
--   iniciar (fila → lavando; uma por vez: só quando nenhuma outra está em andamento), concluir (→ concluída, libera a próxima),
--   secar (lavando → secando; a tela não oferece mais, a etapa ficou só para as lavagens antigas),
--   voltar (desfaz a última etapa), cancelar (com motivo), reabrir (cancelada → fim da fila), subir / descer (na fila).
create or replace function public.lavagem_acao(p_id uuid, p_acao text, p_motivo text default null)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  l public.lavagens;
  v_vizinho public.lavagens;
  v_livres uuid[];
  v_plano jsonb;
  v_motivo text := left(btrim(coalesce(p_motivo, '')), 300);
begin
  perform public._exigir_vendedor();
  if not public.tem_permissao('gerenciar_lavagens') then raise exception 'Seu perfil não gerencia a fila de lavagem.'; end if;
  select * into l from public.lavagens where id = p_id for update;
  if l.id is null then raise exception 'Lavagem não encontrada.'; end if;
  if l.meta_p1_numero is not null and p_acao in ('cancelar', 'reabrir', 'pagar', 'despagar') then
    raise exception 'Esta lavagem é da entrada de P1 #%: cancele a entrada em Metas de P1.', l.meta_p1_numero;
  end if;

  if p_acao = 'iniciar' then
    if l.status <> 'fila' then raise exception 'Só uma lavagem na fila pode ser iniciada.'; end if;
    v_livres := public._lavagem_maquinas_livres(l.id);
    if cardinality(v_livres) < 1 then
      raise exception 'Todas as máquinas estão ocupadas (ou não há máquinas cadastradas na Gestão). Conclua uma lavagem para iniciar a próxima.';
    end if;
    -- Divide entre as máquinas livres (plano por máquina): ocupa as que recebem lote; tempo e custo são os delas.
    v_plano := public._lavagem_aplicar_plano(l.id, v_livres);
    update public.lavagens set status = 'lavando', iniciada_em = now(),
      maquinas_ids = array(select (e->>'id')::uuid from jsonb_array_elements(v_plano->'maquinas') e),
      maquinas = jsonb_array_length(v_plano->'maquinas')
    where id = l.id;
  elsif p_acao = 'secar' then
    if l.status <> 'lavando' then raise exception 'Só uma lavagem em andamento vai para a secagem.'; end if;
    update public.lavagens set status = 'secando', secagem_em = now() where id = l.id;
  elsif p_acao = 'concluir' then
    if l.status not in ('lavando', 'secando') then raise exception 'Só uma lavagem em andamento pode ser concluída.'; end if;
    update public.lavagens set status = 'concluida', concluida_em = now() where id = l.id;
  elsif p_acao = 'voltar' then
    if l.status = 'lavando' then
      update public.lavagens set status = 'fila', iniciada_em = null, maquinas = null, maquinas_ids = null where id = l.id;
      perform public._lavagem_aplicar_plano(l.id);  -- volta à estimativa com todas as máquinas
    elsif l.status = 'secando' then update public.lavagens set status = 'lavando', secagem_em = null where id = l.id;
    elsif l.status = 'concluida' then
      if l.venda_id is not null then raise exception 'Esta lavagem já tem a venda #% registrada: não dá para desfazer a conclusão.', l.venda_numero; end if;
      v_livres := public._lavagem_maquinas_livres(l.id);
      if not coalesce(l.maquinas_ids, '{}') <@ v_livres then
        raise exception 'As máquinas desta lavagem já estão ocupadas. Conclua a outra lavagem antes de desfazer esta conclusão.';
      end if;
      update public.lavagens set status = case when secagem_em is null then 'lavando' else 'secando' end, concluida_em = null
      where id = l.id;
    else raise exception 'Não há etapa para desfazer.'; end if;
  elsif p_acao = 'cancelar' then
    if l.status in ('concluida', 'cancelada') then raise exception 'Esta lavagem já foi encerrada.'; end if;
    if length(v_motivo) < 3 then raise exception 'Informe o motivo do cancelamento.'; end if;
    update public.lavagens set status = 'cancelada', cancelada_em = now(), cancelada_motivo = v_motivo,
      maquinas = null, maquinas_ids = null where id = l.id;
  elsif p_acao = 'reabrir' then
    if l.status <> 'cancelada' then raise exception 'Só uma lavagem cancelada pode ser reaberta.'; end if;
    update public.lavagens set status = 'fila', cancelada_em = null, cancelada_motivo = null, iniciada_em = null,
      secagem_em = null, posicao = coalesce((select max(posicao) from public.lavagens), 0) + 1
    where id = l.id;
    perform public._lavagem_aplicar_plano(l.id);
  elsif p_acao = 'pagar' then
    if l.status = 'cancelada' then raise exception 'Esta lavagem foi cancelada.'; end if;
    if l.venda_id is not null then raise exception 'Esta lavagem já tem a venda registrada.'; end if;
    if l.pago_antecipado then raise exception 'O cliente desta lavagem já foi pago.'; end if;
    update public.lavagens set pago_antecipado = true, pago_em = now(), pago_por = public._nome_logado() where id = l.id;
  elsif p_acao = 'despagar' then
    if not l.pago_antecipado then raise exception 'Esta lavagem não está marcada como paga.'; end if;
    if l.venda_id is not null then raise exception 'Esta lavagem já tem a venda registrada.'; end if;
    update public.lavagens set pago_antecipado = false, pago_em = null, pago_por = null where id = l.id;
  elsif p_acao in ('subir', 'descer') then
    if l.status <> 'fila' then raise exception 'Só dá para mudar a ordem de quem está na fila.'; end if;
    if p_acao = 'subir' then
      select * into v_vizinho from public.lavagens where status = 'fila' and posicao < l.posicao order by posicao desc limit 1 for update;
    else
      select * into v_vizinho from public.lavagens where status = 'fila' and posicao > l.posicao order by posicao limit 1 for update;
    end if;
    if v_vizinho.id is null then return; end if;
    update public.lavagens set posicao = v_vizinho.posicao where id = l.id;
    update public.lavagens set posicao = l.posicao where id = v_vizinho.id;
  else
    raise exception 'Ação inválida.';
  end if;

  update public.lavagens set atualizado_por = public._nome_logado(), atualizado_em = now(), discord_ok = false where id = l.id;
  perform public._lavagens_discord_tentar();
end;
$$;

-- Registra a venda de uma lavagem concluída (oferecida ao concluir, como na confirmação da calculadora), em nome de
-- quem registra: o serviço vai com a quantidade = valor a lavar ÷ preço bruto (pista ou parceria) e a conta é a da
-- registrar_venda. Na parceria, a parceria da lavagem (ou a escolhida agora, se a lavagem não tem). A lavagem fica ligada à venda.
create or replace function public.registrar_venda_lavagem(p_lavagem_id uuid, p_parceria_id uuid default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  l public.lavagens;
  p public.produtos;
  v_parceria uuid;
  v_preco numeric;
  v_qtd bigint;
  v_venda jsonb;
begin
  perform public._exigir_vendedor();
  select * into l from public.lavagens where id = p_lavagem_id for update;
  if l.id is null then raise exception 'Lavagem não encontrada.'; end if;
  if l.meta_p1_numero is not null then raise exception 'Esta lavagem é da entrada de P1 #% e não tem venda.', l.meta_p1_numero; end if;
  if l.status <> 'concluida' then raise exception 'A venda é registrada quando a lavagem é concluída.'; end if;
  if l.venda_id is not null then raise exception 'Esta lavagem já tem a venda #% registrada.', l.venda_numero; end if;
  select * into p from public.produtos where id = l.produto_id and servico and ativo;
  if p.id is null then raise exception 'O serviço desta lavagem não está mais disponível no cadastro.'; end if;
  if l.com_parceria then
    v_parceria := coalesce(l.parceria_id, p_parceria_id);
    if v_parceria is null then raise exception 'Selecione a parceria (cliente da venda).'; end if;
  end if;
  v_preco := case when l.com_parceria and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end;
  if coalesce(v_preco, 0) <= 0 then raise exception 'O serviço está sem preço bruto no cadastro.'; end if;
  v_qtd := round(l.valor / v_preco);
  if v_qtd < 1 then raise exception 'Valor da lavagem pequeno demais para o preço do serviço.'; end if;

  perform set_config('bd.venda_lavagem', 'on', true);
  -- Membro: o percentual de membro gravado na lavagem e sem comissão. O percentual da lavagem é o gravado na lavagem (o das máquinas que lavaram),
  -- com a precisão do valor gravado, para a venda bater com o que a fila mostrou.
  perform set_config('bd.venda_membro', case when l.membro then 'on' else '' end, true);
  perform set_config('bd.taxa_membro', case when l.membro then coalesce(l.taxa_membro, 0)::text else '' end, true);
  perform set_config('bd.taxa_lavagem', coalesce(case when l.valor > 0 and l.valor_lavagem is not null
                                                     then (l.valor_lavagem / l.valor * 100)::text end, ''), true);
  v_venda := public.registrar_venda(
    jsonb_build_array(jsonb_build_object('produto_id', p.id, 'quantidade', v_qtd)),
    v_parceria,
    case when l.com_parceria then null else l.nome end,
    left('Lavagem #' || l.numero || case when l.membro then ' (membro)' else '' end || ' · ID ' || l.id_cliente
         || case when l.pago_antecipado then ' · cliente pago antecipado' else '' end || coalesce(' · ' || l.observacao, ''), 300));
  perform set_config('bd.venda_lavagem', 'off', true);
  perform set_config('bd.venda_membro', '', true);
  perform set_config('bd.taxa_membro', '', true);
  perform set_config('bd.taxa_lavagem', '', true);

  -- a lavagem fica com os valores da venda (inteiros, sem centavos), para o que se mostra bater com o que se deposita
  update public.lavagens x set valor_lavagem = coalesce(i.valor_maquina, x.valor_lavagem), valor_secagem = coalesce(i.valor_secagem, x.valor_secagem),
    valor_cliente = coalesce(i.valor_cliente, x.valor_cliente), valor_organizacao = coalesce(i.subtotal, x.valor_organizacao)
  from public.venda_itens i where i.venda_id = (v_venda->>'id')::uuid and i.valor_bruto is not null and x.id = l.id;
  update public.lavagens set venda_id = (v_venda->>'id')::uuid, venda_numero = (v_venda->>'numero')::bigint,
    parceria_id = coalesce(parceria_id, v_parceria),
    parceria_nome = coalesce(parceria_nome, (select nome from public.parcerias where id = v_parceria)),
    atualizado_por = public._nome_logado(), atualizado_em = now(), discord_ok = false
  where id = l.id;
  perform public._lavagens_discord_tentar();
  return v_venda || jsonb_build_object('quantidade', v_qtd);
end;
$$;

revoke execute on function public.registrar_venda_lavagem(uuid, uuid) from public, anon;
grant execute on function public.registrar_venda_lavagem(uuid, uuid) to authenticated;

revoke execute on function public.salvar_lavagem(uuid, uuid, text, text, text, numeric, boolean, uuid, text, uuid, boolean, boolean, text) from public, anon;
revoke execute on function public.lavagem_acao(uuid, text, text) from public, anon;
grant execute on function public.salvar_lavagem(uuid, uuid, text, text, text, numeric, boolean, uuid, text, uuid, boolean, boolean, text) to authenticated;
grant execute on function public.lavagem_acao(uuid, text, text) to authenticated;

-- -----------------------------------------------------------------------------
-- Fila de fabricação de mochilas (página Fabricação, aba Mochilas)
-- -----------------------------------------------------------------------------
-- Cada pedido de mochilas entra numa fila com a quantidade (e, opcionalmente, para quem e uma observação). Cada mochila
-- gasta o craft do produto (o total fica gravado no pedido). Os pedidos vêm da calculadora (produtos marcados "vai para a
-- fila"), com pista ou parceria e o cliente; a venda é registrada ao concluir. As impressoras 3D (aba Gestão) fazem até o máximo por vez,
-- numa rodada (5 s por padrão); acima do máximo o pedido vira lotes, um por impressora livre, rodando em paralelo.
-- Etapas: na fila → fabricando → concluída; ou cancelada, com o motivo.
-- Permissões: ver_lavagens (página Fabricação), agendar_mochila e gerenciar_mochilas.
-- Migração (uma vez só, quando a tabela ainda não existe): quem agenda / gerencia lavagens faz o mesmo com as mochilas.
do $$
begin
  if to_regclass('public.mochilas') is null then
    update public.perfis set permissoes = permissoes || array['agendar_mochila']
     where 'agendar_lavagem' = any (permissoes) and not ('agendar_mochila' = any (permissoes));
    update public.perfis set permissoes = permissoes || array['gerenciar_mochilas']
     where 'gerenciar_lavagens' = any (permissoes) and not ('gerenciar_mochilas' = any (permissoes));
  end if;
end $$;

create table if not exists public.mochilas (
  id uuid primary key default gen_random_uuid(),
  numero bigint generated always as identity,
  quantidade int not null check (quantidade between 1 and 100000),
  nome text check (nome is null or length(nome) between 1 and 60),
  observacao text check (observacao is null or length(observacao) <= 300),
  materiais jsonb not null default '[]',   -- total do pedido: [{"material": "Fio", "quantidade": 50}, ...]
  lotes int not null default 1,            -- quantidade ÷ máximo por impressora (ao agendar / editar)
  segundos int not null default 5,         -- tempo de uma rodada (ao agendar / editar)
  impressoras int,                         -- quantas o pedido ocupa (ao iniciar)
  status text not null default 'fila' check (status in ('fila', 'fabricando', 'concluida', 'cancelada')),
  posicao bigint not null default 0,
  criado_por_id uuid references public.vendedores (id) on delete set null,
  criado_por_nome text,
  criado_em timestamptz not null default now(),
  iniciada_em timestamptz,
  concluida_em timestamptz,
  cancelada_em timestamptz,
  cancelada_motivo text,
  atualizado_por text,
  atualizado_em timestamptz
);
create index if not exists mochilas_status_idx on public.mochilas (status, posicao);

-- Leitura: quem vê a página Fabricação. Gravação: só pelas funções abaixo.
alter table public.mochilas enable row level security;
revoke all on public.mochilas from anon, authenticated;
grant select on public.mochilas to authenticated;
drop policy if exists mochilas_leitura on public.mochilas;
create policy mochilas_leitura on public.mochilas for select to authenticated
  using (public.tem_permissao('ver_lavagens'));

-- Produto fabricado e nome dele no pedido.
alter table public.mochilas add column if not exists produto_id uuid references public.produtos (id) on delete set null;
alter table public.mochilas add column if not exists produto_nome text;
-- Venda: pista ou parceria (como na calculadora), o cliente (nome; na parceria, o parceiro) e a venda registrada ao concluir.
alter table public.mochilas add column if not exists com_parceria boolean not null default false;
alter table public.mochilas add column if not exists parceria_id uuid references public.parcerias (id) on delete set null;
alter table public.mochilas add column if not exists parceria_nome text;
alter table public.mochilas add column if not exists venda_id uuid references public.vendas (id) on delete set null;
alter table public.mochilas add column if not exists venda_numero bigint;

drop function if exists public._mochila_materiais_un();

-- Impressoras que o pedido ocupa (ao iniciar) e a duração total em segundos (plano por impressora, ao agendar / editar e
-- ao iniciar). Migração (uma vez só): duração dos pedidos abertos pela conta antiga; os em andamento ocupam as primeiras impressoras.
do $$
declare
  r record;
  v_livres uuid[];
  v_total int := greatest(coalesce((select fabricacao_impressoras from public.configuracoes where id = 1), 1), 1);
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'mochilas' and column_name = 'impressoras_ids') then
    alter table public.mochilas add column impressoras_ids uuid[];
    alter table public.mochilas add column duracao numeric(14, 2);
    for r in select * from public.mochilas where status in ('fila', 'fabricando') order by iniciada_em nulls last, posicao loop
      update public.mochilas set duracao = r.segundos * ceil(greatest(r.lotes, 1)::numeric
        / greatest(least(coalesce(r.impressoras, least(r.lotes, v_total)), greatest(r.lotes, 1)), 1)) where id = r.id;
      if r.status = 'fabricando' then
        select coalesce(array_agg(id order by ordem, nome, id), '{}') into v_livres from (
          select m.id, m.ordem, m.nome from public.maquinas m
          where m.tipo = 'impressora' and m.ativo
            and not exists (select 1 from public.mochilas x where m.id = any (coalesce(x.impressoras_ids, '{}')))
          order by m.ordem, m.nome, m.id limit greatest(coalesce(r.impressoras, 1), 1)) x;
        update public.mochilas set impressoras_ids = v_livres, impressoras = cardinality(v_livres) where id = r.id;
      end if;
    end loop;
  end if;
end $$;


-- Impressoras, máximo por impressora e segundos por rodada, para as páginas.
create or replace function public.fabricacao_config()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object('impressoras', count(*), 'lista', coalesce(jsonb_agg(jsonb_build_object(
           'id', m.id, 'nome', m.nome, 'tempo', m.tempo, 'capacidade', m.capacidade, 'melhorias', m.melhorias) order by m.ordem, m.nome, m.id), '[]'::jsonb))
  from public.maquinas m where m.tipo = 'impressora' and m.ativo;
$$;
revoke execute on function public.fabricacao_config() from public, anon;
grant execute on function public.fabricacao_config() to authenticated;

-- Impressoras livres agora (cada pedido em andamento ocupa as suas), na ordem do cadastro.
drop function if exists public._mochila_impressoras_livres(uuid);
create or replace function public._mochila_impressoras_livres(p_exceto uuid default null)
returns uuid[]
language sql stable
set search_path = public
as $$
  select coalesce(array_agg(m.id order by m.ordem, m.nome, m.id), '{}')
  from public.maquinas m
  where m.tipo = 'impressora' and m.ativo
    and not exists (select 1 from public.mochilas x where x.status = 'fabricando'
                    and x.id is distinct from p_exceto and m.id = any (coalesce(x.impressoras_ids, '{}')));
$$;

-- Agenda (p_id nulo, pela calculadora, permissão agendar_mochila) ou edita (permissão gerenciar_mochilas) um pedido de
-- fabricação: o produto (marcado "vai para a fila", não serviço), a quantidade, pista ou parceria e o cliente.
-- Na edição, produto e tipo nulos ficam como estão. Os materiais são o craft do produto × a quantidade.
drop function if exists public.salvar_mochila(uuid, int, text, text);
create or replace function public.salvar_mochila(
  p_id uuid,
  p_produto_id uuid,
  p_quantidade int,
  p_com_parceria boolean default null,
  p_parceria_id uuid default null,
  p_nome text default null,
  p_observacao text default null
)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  m public.mochilas;
  v_plano jsonb;
  v_nome text := nullif(left(btrim(coalesce(p_nome, '')), 60), '');
  v_obs text := nullif(left(btrim(coalesce(p_observacao, '')), 300), '');
  v_mat jsonb;
  v_vendedor public.vendedores;
  v_produto public.produtos;
  v_com boolean;
  v_parceria public.parcerias;
begin
  v_vendedor := public._exigir_vendedor();
  if p_id is null then
    if not public.tem_permissao('agendar_mochila') then raise exception 'Seu perfil não agenda a fabricação.'; end if;
  else
    if not public.tem_permissao('gerenciar_mochilas') then raise exception 'Seu perfil não edita a fila de fabricação.'; end if;
    select * into m from public.mochilas where id = p_id for update;
    if m.id is null then raise exception 'Pedido não encontrado.'; end if;
    if m.status <> 'fila' then raise exception 'Só um pedido na fila pode ser editado.'; end if;
  end if;

  select * into v_produto from public.produtos where id = coalesce(p_produto_id, m.produto_id);
  if v_produto.id is null or v_produto.servico or not v_produto.vai_fila
     or (not v_produto.ativo and v_produto.id is distinct from m.produto_id) then
    raise exception 'Escolha um produto que vai para a fila de fabricação.';
  end if;
  if p_quantidade is null or p_quantidade < 1 or p_quantidade > 100000 then
    raise exception 'Informe a quantidade (1 a 100.000).';
  end if;

  v_com := coalesce(p_com_parceria, m.com_parceria, false);
  if v_com then
    select * into v_parceria from public.parcerias where id = coalesce(p_parceria_id, m.parceria_id) and (ativo or id = m.parceria_id);
    if v_parceria.id is null then raise exception 'Selecione o parceiro (cliente da venda).'; end if;
    v_nome := v_parceria.nome;
  end if;

  v_mat := public._craft_total(v_produto.craft, p_quantidade);
  -- Estimativa com todas as impressoras: lotes e duração (o pedido é dividido entre elas ao iniciar).
  v_plano := public._plano_maquinas('impressora', p_quantidade, null, v_produto.categoria);
  if v_plano is null then raise exception 'Cadastre as impressoras 3D na aba Gestão do painel.'; end if;

  if p_id is null then
    insert into public.mochilas (produto_id, produto_nome, quantidade, nome, observacao, materiais, lotes, duracao, posicao,
                                 com_parceria, parceria_id, parceria_nome, criado_por_id, criado_por_nome)
    values (v_produto.id, v_produto.nome, p_quantidade, v_nome, v_obs, v_mat, (v_plano->>'lotes')::int, (v_plano->>'duracao')::numeric,
            coalesce((select max(posicao) from public.mochilas), 0) + 1,
            v_com, v_parceria.id, v_parceria.nome,
            v_vendedor.id, coalesce(v_vendedor.nome_discord, v_vendedor.nome))
    returning * into m;
  else
    update public.mochilas set produto_id = v_produto.id, produto_nome = v_produto.nome,
      quantidade = p_quantidade, nome = v_nome, observacao = v_obs, materiais = v_mat,
      lotes = (v_plano->>'lotes')::int, duracao = (v_plano->>'duracao')::numeric,
      com_parceria = v_com, parceria_id = v_parceria.id, parceria_nome = v_parceria.nome,
      atualizado_por = public._nome_logado(), atualizado_em = now()
    where id = m.id returning * into m;
  end if;
  return jsonb_build_object('id', m.id, 'numero', m.numero);
end;
$$;

-- Etapas e ordem da fila (permissão gerenciar_mochilas): iniciar (com impressora livre), concluir, voltar (desfaz a
-- última etapa), cancelar (com motivo), reabrir (cancelado volta ao fim da fila), subir e descer.
create or replace function public.mochila_acao(p_id uuid, p_acao text, p_motivo text default null)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  m public.mochilas;
  v_vizinho public.mochilas;
  v_livres uuid[];
  v_plano jsonb;
  v_motivo text;
begin
  perform public._exigir_vendedor();
  if not public.tem_permissao('gerenciar_mochilas') then raise exception 'Seu perfil não gerencia a fila de mochilas.'; end if;
  select * into m from public.mochilas where id = p_id for update;
  if m.id is null then raise exception 'Pedido não encontrado.'; end if;

  if p_acao = 'iniciar' then
    if m.status <> 'fila' then raise exception 'Só um pedido na fila pode ser iniciado.'; end if;
    v_livres := public._mochila_impressoras_livres(m.id);
    if cardinality(v_livres) < 1 then
      raise exception 'Todas as impressoras estão ocupadas (ou não há impressoras cadastradas na Gestão). Conclua um pedido para iniciar o próximo.';
    end if;
    -- Divide entre as impressoras livres (plano por impressora): ocupa as que recebem lote.
    v_plano := public._plano_maquinas('impressora', m.quantidade, v_livres,
      (select categoria from public.produtos where id = m.produto_id));
    update public.mochilas set status = 'fabricando', iniciada_em = now(),
      impressoras_ids = array(select (e->>'id')::uuid from jsonb_array_elements(v_plano->'maquinas') e),
      impressoras = jsonb_array_length(v_plano->'maquinas'),
      lotes = (v_plano->>'lotes')::int, duracao = (v_plano->>'duracao')::numeric
    where id = m.id;
  elsif p_acao = 'concluir' then
    if m.status <> 'fabricando' then raise exception 'Só um pedido em fabricação pode ser concluído.'; end if;
    update public.mochilas set status = 'concluida', concluida_em = now() where id = m.id;
  elsif p_acao = 'voltar' then
    if m.status = 'fabricando' then
      v_plano := public._plano_maquinas('impressora', m.quantidade, null,
        (select categoria from public.produtos where id = m.produto_id));
      update public.mochilas set status = 'fila', iniciada_em = null, impressoras = null, impressoras_ids = null,
        lotes = coalesce((v_plano->>'lotes')::int, lotes), duracao = coalesce((v_plano->>'duracao')::numeric, duracao) where id = m.id;
    elsif m.status = 'concluida' then
      if m.venda_id is not null then raise exception 'Este pedido já tem a venda #% registrada: não dá para desfazer a conclusão.', m.venda_numero; end if;
      v_livres := public._mochila_impressoras_livres(m.id);
      if not coalesce(m.impressoras_ids, '{}') <@ v_livres then
        raise exception 'As impressoras deste pedido já estão ocupadas. Conclua o outro pedido antes de desfazer esta conclusão.';
      end if;
      update public.mochilas set status = 'fabricando', concluida_em = null where id = m.id;
    else
      raise exception 'Não há etapa para desfazer.';
    end if;
  elsif p_acao = 'cancelar' then
    if m.status in ('concluida', 'cancelada') then raise exception 'Este pedido já foi encerrado.'; end if;
    v_motivo := nullif(left(btrim(coalesce(p_motivo, '')), 300), '');
    if v_motivo is null or length(v_motivo) < 3 then raise exception 'Informe o motivo do cancelamento.'; end if;
    update public.mochilas set status = 'cancelada', cancelada_em = now(), cancelada_motivo = v_motivo,
      iniciada_em = null, impressoras = null, impressoras_ids = null where id = m.id;
  elsif p_acao = 'reabrir' then
    if m.status <> 'cancelada' then raise exception 'Só um pedido cancelado pode ser reaberto.'; end if;
    update public.mochilas set status = 'fila', cancelada_em = null, cancelada_motivo = null,
      posicao = coalesce((select max(posicao) from public.mochilas), 0) + 1 where id = m.id;
  elsif p_acao in ('subir', 'descer') then
    if m.status <> 'fila' then raise exception 'Só um pedido na fila muda de lugar.'; end if;
    if p_acao = 'subir' then
      select * into v_vizinho from public.mochilas where status = 'fila' and posicao < m.posicao order by posicao desc limit 1 for update;
    else
      select * into v_vizinho from public.mochilas where status = 'fila' and posicao > m.posicao order by posicao limit 1 for update;
    end if;
    if v_vizinho.id is null then return; end if;
    update public.mochilas set posicao = v_vizinho.posicao where id = m.id;
    update public.mochilas set posicao = m.posicao where id = v_vizinho.id;
  else
    raise exception 'Ação desconhecida.';
  end if;
  update public.mochilas set atualizado_por = public._nome_logado(), atualizado_em = now() where id = m.id;
end;
$$;

-- Registra a venda de um pedido de fabricação concluído (oferecida ao concluir, como na lavagem), em nome de quem
-- registra, pelo registrar_venda (preços, comissão e craft atuais). Na parceria, a do pedido (ou a escolhida agora).
create or replace function public.registrar_venda_fabricacao(p_id uuid, p_parceria_id uuid default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  m public.mochilas;
  v_parceria uuid;
  v_venda jsonb;
begin
  perform public._exigir_vendedor();
  select * into m from public.mochilas where id = p_id for update;
  if m.id is null then raise exception 'Pedido não encontrado.'; end if;
  if m.status <> 'concluida' then raise exception 'A venda é registrada quando a fabricação é concluída.'; end if;
  if m.venda_id is not null then raise exception 'Este pedido já tem a venda #% registrada.', m.venda_numero; end if;
  if m.com_parceria then
    v_parceria := coalesce(m.parceria_id, p_parceria_id);
    if v_parceria is null then raise exception 'Selecione a parceria (cliente da venda).'; end if;
  end if;

  perform set_config('bd.venda_lavagem', 'on', true);
  v_venda := public.registrar_venda(
    jsonb_build_array(jsonb_build_object('produto_id', m.produto_id, 'quantidade', m.quantidade)),
    v_parceria,
    case when m.com_parceria then null else m.nome end,
    left('Fabricação #' || m.numero || coalesce(' · ' || m.observacao, ''), 300));
  perform set_config('bd.venda_lavagem', 'off', true);

  update public.mochilas set venda_id = (v_venda->>'id')::uuid, venda_numero = (v_venda->>'numero')::bigint,
    parceria_id = coalesce(parceria_id, v_parceria),
    parceria_nome = coalesce(parceria_nome, (select nome from public.parcerias where id = v_parceria)),
    atualizado_por = public._nome_logado(), atualizado_em = now()
  where id = m.id;
  return v_venda;
end;
$$;

revoke execute on function public.salvar_mochila(uuid, uuid, int, boolean, uuid, text, text) from public, anon;
revoke execute on function public.mochila_acao(uuid, text, text) from public, anon;
revoke execute on function public.registrar_venda_fabricacao(uuid, uuid) from public, anon;
grant execute on function public.salvar_mochila(uuid, uuid, int, boolean, uuid, text, text) to authenticated;
grant execute on function public.mochila_acao(uuid, text, text) to authenticated;
grant execute on function public.registrar_venda_fabricacao(uuid, uuid) to authenticated;

-- -----------------------------------------------------------------------------
-- Ações (Elites) e metas de P1 (página ⚔️ Ações e P1)
-- -----------------------------------------------------------------------------
-- Cada registro sai em nome de quem registra, com o percentual de bonificação da Gestão (gravado no registro) e o bônus
-- (percentual × dinheiro ganho), pago a quem registrou no pagamento semanal, junto com a comissão.
-- Permissões: registrar_acao (vê e registra a aba Ações), registrar_p1 (vê e registra a aba P1; ex.: perfil ligado ao
-- cargo P1 do Discord) e gerenciar_registros (cancela, com motivo, nas abas que a pessoa vê).

-- Participantes de cada ação: [{id (Discord, opcional), nome}].
alter table public.acoes add column if not exists participantes jsonb not null default '[]'::jsonb;

-- Membros do servidor do Discord (para escolher os participantes das ações). O bot lê a lista do servidor
-- (precisa do "Server Members Intent" ligado no Discord Developer Portal → Bot); sem ele, a lista usa os cadastrados.
create table if not exists public.discord_membros (
  discord_id text primary key,
  nome text not null,                 -- apelido no servidor, ou nome global, ou usuário
  usuario text,                       -- nome de usuário (@)
  avatar text,
  cargos text[] not null default '{}',
  atualizado_em timestamptz not null default now()
);
alter table public.discord_membros enable row level security;
revoke all on public.discord_membros from anon, authenticated;

-- Guarda (ou atualiza) um membro do servidor vindo da API do Discord; bots ficam de fora. Devolve o ID (null = bot).
create or replace function public._discord_membro_salvar(m jsonb)
returns text
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_id text := m->'user'->>'id';
begin
  if v_id is null or coalesce((m->'user'->>'bot')::boolean, false) then return null; end if;
  insert into public.discord_membros (discord_id, nome, usuario, avatar, cargos, atualizado_em)
  values (v_id,
          left(coalesce(nullif(m->>'nick', ''), nullif(m->'user'->>'global_name', ''), m->'user'->>'username'), 80),
          m->'user'->>'username',
          m->'user'->>'avatar',
          coalesce((select array_agg(x) from jsonb_array_elements_text(m->'roles') x), '{}'),
          now())
  on conflict (discord_id) do update set nome = excluded.nome, usuario = excluded.usuario, avatar = excluded.avatar,
    cargos = excluded.cargos, atualizado_em = excluded.atualizado_em;
  return v_id;
end;
$$;

-- Lê os membros do servidor e substitui a lista. Com o "Server Members Intent" ligado, lista todos (páginas de 1.000);
-- sem ele, usa a busca do Discord (não precisa do intent), uma por letra e número inicial do apelido / usuário.
-- Devolve a quantidade; erros vão para discord_estado ('erro_membros') e a função devolve null.
set check_function_bodies = off;
create or replace function public._discord_membros_sincronizar()
returns int
language plpgsql volatile security definer
set search_path = public, extensions
as $$
declare
  v_srv text := (select discord_servidor_id from public.configuracoes where id = 1);
  v_depois text := '0';
  v_ids text[] := '{}';
  v_id text;
  v_letra text;
  s int;
  b jsonb;
  m jsonb;
begin
  if v_srv is null or public._token_bot() is null or not exists (select 1 from pg_extension where extname = 'http') then
    return null;
  end if;
  loop
    select a.status, a.corpo into s, b from public._discord_api('GET', '/guilds/' || v_srv || '/members?limit=1000&after=' || v_depois) a;
    exit when s <> 200;
    for m in select * from jsonb_array_elements(b) loop
      v_depois := m->'user'->>'id';
      v_id := public._discord_membro_salvar(m);
      if v_id is not null then v_ids := v_ids || v_id; end if;
    end loop;
    exit when jsonb_array_length(b) < 1000;
  end loop;

  if s = 403 then
    -- Sem o intent: busca por cada letra / número inicial.
    v_ids := '{}';
    foreach v_letra in array string_to_array('a b c d e f g h i j k l m n o p q r s t u v w x y z 0 1 2 3 4 5 6 7 8 9 _ .', ' ') loop
      select a.status, a.corpo into s, b from public._discord_api('GET', '/guilds/' || v_srv || '/members/search?limit=1000&query=' || v_letra) a;
      exit when s <> 200;
      for m in select * from jsonb_array_elements(b) loop
        v_id := public._discord_membro_salvar(m);
        if v_id is not null and not (v_id = any (v_ids)) then v_ids := v_ids || v_id; end if;
      end loop;
    end loop;
  end if;

  if s <> 200 then
    insert into public.discord_estado (chave, valor, em) values ('erro_membros', public._discord_msg_erro(s, b), now())
    on conflict (chave) do update set valor = excluded.valor, em = excluded.em;
    return null;
  end if;
  delete from public.discord_membros where not (discord_id = any (v_ids));
  delete from public.discord_estado where chave = 'erro_membros';
  insert into public.discord_estado (chave, valor, em) values ('membros_em', now()::text, now())
  on conflict (chave) do update set valor = excluded.valor, em = excluded.em;
  return cardinality(v_ids);
exception when others then
  insert into public.discord_estado (chave, valor, em) values ('erro_membros', left(sqlerrm, 300), now())
  on conflict (chave) do update set valor = excluded.valor, em = excluded.em;
  return null;
end;
$$;

-- Busca ao digitar (página ⚔️ Ações e P1): pelo começo do apelido no servidor ou do usuário, direto no Discord.
-- Guarda os encontrados na lista. Devolve [{id, nome, usuario, cadastrado}].
create or replace function public.buscar_membros_discord(p_texto text)
returns jsonb
language plpgsql volatile security definer
set search_path = public, extensions
as $$
declare
  v_srv text := (select discord_servidor_id from public.configuracoes where id = 1);
  v_q text := left(btrim(coalesce(p_texto, '')), 32);
  v_ids text[] := '{}';
  v_id text;
  s int;
  b jsonb;
  m jsonb;
begin
  if not (public.tem_permissao('registrar_acao') or public.tem_permissao('registrar_p1')
          or public.tem_permissao('agendar_lavagem') or public.tem_permissao('gerenciar_lavagens')) then
    raise exception 'Seu perfil não consulta os membros do Discord.';
  end if;
  if v_q = '' or v_srv is null or public._token_bot() is null or not exists (select 1 from pg_extension where extname = 'http') then
    return '[]'::jsonb;
  end if;
  select a.status, a.corpo into s, b
  from public._discord_api('GET', '/guilds/' || v_srv || '/members/search?limit=25&query=' || extensions.urlencode(v_q)) a;
  if s <> 200 then return '[]'::jsonb; end if;
  for m in select * from jsonb_array_elements(b) loop
    v_id := public._discord_membro_salvar(m);
    if v_id is not null then v_ids := v_ids || v_id; end if;
  end loop;
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', d.discord_id, 'nome', d.nome, 'usuario', d.usuario,
                                        'cadastrado', exists (select 1 from public.vendedores v where v.discord_id = d.discord_id and v.ativo))
                     order by lower(d.nome))
    from public.discord_membros d where d.discord_id = any (v_ids)), '[]'::jsonb);
exception when others then
  return '[]'::jsonb;
end;
$$;
reset check_function_bodies;
revoke execute on function public._discord_membro_salvar(jsonb) from public, anon, authenticated;
revoke execute on function public.buscar_membros_discord(text) from public, anon;
grant execute on function public.buscar_membros_discord(text) to authenticated;

-- Opções de participantes para a página: membros do Discord (lista do bot) + cadastrados no site, sem repetir.
-- A lista é relida do servidor pelo agendamento (a cada 30 min); p_atualizar fica por compatibilidade.
create or replace function public.participantes_opcoes(p_atualizar boolean default false)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_em timestamptz := (select em from public.discord_estado where chave = 'membros_em');
begin
  if not (public.tem_permissao('registrar_acao') or public.tem_permissao('registrar_p1')
          or public.tem_permissao('agendar_lavagem') or public.tem_permissao('gerenciar_lavagens')) then
    raise exception 'Seu perfil não consulta os membros do Discord.';
  end if;
  return jsonb_build_object(
    'membros', coalesce((
      select jsonb_agg(jsonb_build_object('id', x.id, 'nome', x.nome, 'usuario', x.usuario, 'cadastrado', x.cadastrado) order by lower(x.nome))
      from (
        select coalesce(d.discord_id, v.discord_id) id,
               coalesce(d.nome, v.nome_discord, v.nome) nome,
               d.usuario,
               v.id is not null cadastrado
        from public.discord_membros d
        full join (select * from public.vendedores where ativo) v on v.discord_id = d.discord_id
      ) x), '[]'::jsonb),
    'discord', exists (select 1 from public.discord_membros),
    'atualizado_em', v_em,
    'erro', (select valor from public.discord_estado where chave = 'erro_membros'));
end;
$$;
revoke execute on function public._discord_membros_sincronizar() from public, anon, authenticated;
revoke execute on function public.participantes_opcoes(boolean) from public, anon;
grant execute on function public.participantes_opcoes(boolean) to authenticated;

-- Participantes informados: [{id, nome}] → lista limpa (nome de 1 a 60, id do Discord opcional), sem repetir, até 100.
create or replace function public._participantes_limpos(p jsonb)
returns jsonb
language sql immutable
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'nome', nome) order by ordem), '[]'::jsonb)
  from (
    select distinct on (coalesce(id, lower(nome))) id, nome, ordem
    from (
      select case when e->>'id' ~ '^\d{17,20}$' then e->>'id' end id,
             left(regexp_replace(btrim(coalesce(e->>'nome', '')), '\s+', ' ', 'g'), 60) nome,
             o ordem
      from jsonb_array_elements(case when jsonb_typeof(p) = 'array' then p else '[]'::jsonb end) with ordinality t(e, o)
    ) y
    where length(nome) >= 1
    order by coalesce(id, lower(nome)), ordem
  ) z
  where ordem <= 1000;
$$;

-- Aviso no canal do Discord (webhook da aba DEV; vazio = não posta). Falha no Discord nunca desfaz o registro.
create or replace function public._notificar_registro(p_tipo text, p_id uuid)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  a public.acoes;
  m public.metas_p1;
  t public.p1_retiradas;
  v_url text;
  v_discord text;
  v_campos jsonb;
  v_corpo jsonb;
  v_pct text;
begin
  select * into c from public.configuracoes where id = 1;
  v_url := nullif(btrim(coalesce(case when p_tipo = 'acao' then c.webhook_acoes else c.webhook_p1 end, '')), '');
  if v_url is null then return; end if;

  if p_tipo = 'acao' then
    select * into a from public.acoes where id = p_id;
    select discord_id into v_discord from public.vendedores where id = a.vendedor_id;
    v_pct := replace(trim_scale(round(a.percentual * 100, 2))::text, '.', ',') || '%';
    v_campos := jsonb_build_array(
      jsonb_build_object('name', 'Resultado', 'value', case when a.vitoria then '🏆 **Vitória**' when a.empate then '🤝 **Empate**' else '💀 **Derrota**' end, 'inline', true),
      jsonb_build_object('name', '💰 Dinheiro ganho', 'value', '**' || public._formatar_valor(a.valor) || '**', 'inline', true),
      jsonb_build_object('name', '🎁 Bônus (' || v_pct || ')', 'value', public._formatar_valor(a.bonus)
        || (select case when count(*) > 1 then E'\n÷ ' || count(*) || ' = **' || public._formatar_valor(min(parte)) || '** cada' else '' end
            from public._acao_partes_de(a))
        || case when c.meta_acao > 0 then E'\n(para quem atingir a meta semanal de ' || public._formatar_valor(c.meta_acao) || ')' else '' end, 'inline', true),
      jsonb_build_object('name', '👑 Responsável', 'value',
        case when a.responsavel_nome is null then coalesce('<@' || nullif(v_discord, '') || '>', a.vendedor_nome)
             else coalesce('<@' || nullif(a.responsavel_discord_id, '') || '>', a.responsavel_nome) end, 'inline', true));
    if a.responsavel_nome is not null then
      v_campos := v_campos || jsonb_build_object('name', '👤 Registrado por', 'value', coalesce('<@' || nullif(v_discord, '') || '>', a.vendedor_nome), 'inline', true);
    end if;
    v_campos := v_campos || (
      select jsonb_build_object('name', '👥 Participantes (' || count(*) || ')',
        'value', left(string_agg(coalesce('<@' || pt.discord_id || '>', pt.nome) || case when pt.responsavel then ' 👑' else '' end, ', '), 1024))
      from public._acao_partes_de(a) pt);
    if jsonb_array_length(a.itens) > 0 then
      v_campos := v_campos || jsonb_build_array(
        public._campo('🎒 Itens usados', (select string_agg(e->>'quantidade' || '× ' || (e->>'nome')
          || case e->>'perdidos' when '0' then ' · nada perdido' when e->>'quantidade' then ' · perdido' else coalesce(' · ' || (e->>'perdidos') || ' perdido(s)', '') end, E'\n' order by o)
          from jsonb_array_elements(a.itens) with ordinality t(e, o)), false),
        public._campo('💸 Custo', public._formatar_valor(a.custo)),
        public._campo(case when a.valor < a.custo then '📉 Prejuízo' else '📈 Lucro' end, '**' || public._formatar_valor(abs(a.valor - a.custo)) || '**'));
    end if;
    if a.observacao is not null then
      v_campos := v_campos || jsonb_build_object('name', '📝 Observação', 'value', left(a.observacao, 1024));
    end if;
    v_corpo := jsonb_build_object(
      'title', left('⚔️ Ação #' || a.numero || ' — ' || a.nome, 256),
      'color', case when a.vitoria then 3066993 when a.empate then 15774258 else 16735086 end,
      'fields', v_campos,
      'timestamp', to_char(a.criado_em at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
  elsif p_tipo = 'retirada' then
    select * into t from public.p1_retiradas where id = p_id;
    select discord_id into v_discord from public.vendedores where id = t.vendedor_id;
    v_campos := jsonb_build_array(
      public._campo('🎯 P1', coalesce('<@' || nullif(t.p1_discord_id, '') || '>', t.p1_nome)),
      public._campo('💼 Total', '**' || public._formatar_valor(t.valor) || '**'),
      public._campo('👤 Registrado por', coalesce('<@' || nullif(v_discord, '') || '>', t.vendedor_nome)),
      public._campo('📦 Itens', (select left(string_agg((e->>'quantidade') || '× ' || (e->>'nome') || ' · '
        || public._formatar_valor((e->>'quantidade')::numeric * (e->>'preco')::numeric), E'\n' order by o), 1024)
        from jsonb_array_elements(t.itens) with ordinality x(e, o)), false));
    if t.observacao is not null then
      v_campos := v_campos || public._campo('📝 Observação', left(t.observacao, 1024), false);
    end if;
    v_corpo := jsonb_build_object(
      'title', '📦 Retirada de P1 #' || t.numero,
      'color', 2001151,
      'fields', v_campos,
      'timestamp', to_char(t.criado_em at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
  else
    select * into m from public.metas_p1 where id = p_id;
    select discord_id into v_discord from public.vendedores where id = m.vendedor_id;
    v_pct := replace(trim_scale(round(m.percentual * 100, 2))::text, '.', ',') || '%';
    v_campos := jsonb_build_array(
      jsonb_build_object('name', '🎯 P1', 'value', coalesce('<@' || nullif(m.p1_discord_id, '') || '>', m.p1_nome, m.vendedor_nome), 'inline', true));
    if m.itens_pegos is not null then
      v_campos := v_campos || jsonb_build_object('name', '📦 Itens pegos', 'value', left(m.itens_pegos, 1024));
    end if;
    if m.itens_perdidos is not null then
      v_campos := v_campos || jsonb_build_object('name', '❌ Itens perdidos', 'value', left(m.itens_perdidos, 1024));
    end if;
    if jsonb_array_length(m.itens) > 0 then
      v_campos := v_campos || public._campo('📦 Itens da facção', (select left(string_agg((e->>'nome') || ' · usou ' || (e->>'usados')
        || ' · perdeu ' || (e->>'perdidos'), E'\n' order by o), 1024) from jsonb_array_elements(m.itens) with ordinality x(e, o)), false);
    end if;
    v_campos := v_campos || jsonb_build_array(
      jsonb_build_object('name', '💵 Dinheiro sujo', 'value', '**' || public._formatar_valor(m.valor) || '**', 'inline', true),
      public._campo('🫧 Limpo', public._formatar_valor(round(m.valor * (100 - m.percentual_lavagem) / 100))
        || E'\n(lavagem ' || replace(trim_scale(m.percentual_lavagem)::text, '.', ',') || '%)'
        || case when m.custo_itens > 0 then E'\n− itens ' || public._formatar_valor(m.custo_itens) else '' end),
      jsonb_build_object('name', '🎁 Bônus (' || v_pct || ')', 'value', public._formatar_valor(m.bonus)
        || case when c.meta_p1 > 0 then E'\n(se atingir a meta semanal de ' || public._formatar_valor(c.meta_p1) || ')' else '' end, 'inline', true),
      jsonb_build_object('name', '👤 Registrado por', 'value', coalesce('<@' || nullif(v_discord, '') || '>' || E'\n', '') || m.vendedor_nome, 'inline', true));
    if m.observacao is not null then
      v_campos := v_campos || jsonb_build_object('name', '📝 Observação', 'value', left(m.observacao, 1024));
    end if;
    -- todo o dinheiro limpo vai para o painel; o bônus é pago no fechamento da semana, como a comissão das vendas
    v_campos := v_campos || public._campo('🏦 Depositar no painel', '**' || public._formatar_valor(round(m.valor * (100 - m.percentual_lavagem) / 100)) || '**'
      || coalesce((select E'\n🫧 depois da lavagem #' || x.numero from public.lavagens x where x.meta_p1_id = m.id order by x.numero desc limit 1), ''), false);
    v_corpo := jsonb_build_object(
      'title', '🎯 Meta P1 #' || m.numero,
      'color', 15774258,
      'fields', v_campos,
      'timestamp', to_char(m.criado_em at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
  end if;

  perform net.http_post(url := v_url, body := jsonb_build_object(
    'username', c.nome_organizacao || case when p_tipo = 'acao' then ' — Ações' else ' — Metas P1' end,
    'avatar_url', public._url_imagem('img/logo.png'),
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb),
    'embeds', jsonb_build_array(v_corpo || jsonb_build_object(
      'footer', jsonb_build_object('text', 'Calculadora ' || c.nome_organizacao, 'icon_url', public._url_imagem('img/logo.png'))))));
exception when others then
  raise warning 'Falha ao avisar registro % %: %', p_tipo, p_id, sqlerrm;
end;
$$;

-- ---- Agendamento de ações, com escalação pelo Discord (botões Participar / Sair)
-- O registro direto deixou de existir: a ação nasce de um agendamento e é registrada ao fechar.
drop function if exists public.registrar_acao(text, boolean, numeric, text);
drop function if exists public.registrar_acao(text, boolean, numeric, text, jsonb);
drop function if exists public.registrar_acao(text, boolean, numeric, text, jsonb, jsonb);
drop function if exists public.registrar_acao(text, boolean, numeric, text, jsonb, jsonb, boolean);

-- Itens informados → lista limpa [{nome, produto_id, quantidade, custo, perde}] (e perdidos, no fechamento). "perde" são os
-- resultados em que o item é perdido; sem informar, vale o da última vez (item novo: todos). Reaproveita a grafia do produto ou do item já
-- informado (ignora maiúsculas e acentos) e guarda o item, com o custo, para as próximas vezes.
create or replace function public._acao_itens_limpos(p jsonb)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  e jsonb;
  v_nome text;
  v_chave text;
  v_qtd numeric;
  v_custo numeric;
  v_produto uuid;
  v_igual text;
  v_perde text[];
  v_perdidos numeric;
  v_chaves text[] := '{}';
  v_lista jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(coalesce(p, '[]'::jsonb)) <> 'array' then raise exception 'Itens inválidos.'; end if;
  for e in select x from jsonb_array_elements(coalesce(p, '[]'::jsonb)) x loop
    v_nome := regexp_replace(btrim(coalesce(e->>'nome', '')), '\s+', ' ', 'g');
    continue when v_nome = '';
    if length(v_nome) > 60 then raise exception 'Nome de item muito longo (máximo 60 caracteres).'; end if;
    begin
      v_qtd := (e->>'quantidade')::numeric;
      v_custo := round((e->>'custo')::numeric, 2);
    exception when others then
      raise exception 'Quantidade ou custo inválido em "%".', v_nome;
    end;
    if v_qtd is null or v_qtd <> trunc(v_qtd) or v_qtd < 1 or v_qtd > 999999 then
      raise exception 'A quantidade de "%" deve ser um número inteiro de 1 a 999.999.', v_nome;
    end if;
    if v_custo is null then raise exception 'Informe o custo de "%" (0 se não tiver).', v_nome; end if;
    if v_custo < 0 or v_custo > 999999999 then raise exception 'Custo inválido em "%".', v_nome; end if;
    v_chave := coalesce(nullif(public._chave_produto(v_nome), ''), lower(v_nome));
    if v_chave = any (v_chaves) then raise exception 'O item "%" está repetido.', v_nome; end if;
    v_chaves := v_chaves || v_chave;
    v_produto := null;
    v_igual := null;
    select pr.id, pr.nome into v_produto, v_igual from public.produtos pr
      where public._chave_produto(pr.nome) = v_chave and not pr.servico order by pr.ativo desc, pr.nome limit 1;
    if v_igual is null then select i.nome into v_igual from public.acoes_itens i where i.chave = v_chave; end if;
    v_nome := coalesce(v_igual, v_nome);
    v_perde := null;
    if jsonb_typeof(e->'perde') = 'array' then
      select coalesce(array_agg(x order by array_position('{vitoria,empate,derrota}'::text[], x)), '{}') into v_perde
        from (select distinct jsonb_array_elements_text(e->'perde') as x) y;
      if not v_perde <@ '{vitoria,empate,derrota}'::text[] then raise exception 'Resultado inválido em "%".', v_nome; end if;
    end if;
    insert into public.acoes_itens as i (chave, nome, custo, perde) values (v_chave, v_nome, v_custo, coalesce(v_perde, '{vitoria,empate,derrota}'))
    on conflict (chave) do update set nome = excluded.nome, custo = excluded.custo, perde = coalesce(v_perde, i.perde), atualizado_em = now()
    returning i.perde into v_perde;
    v_lista := v_lista || jsonb_build_array(jsonb_build_object('nome', v_nome, 'produto_id', v_produto, 'quantidade', v_qtd, 'custo', v_custo, 'perde', v_perde));
    if e->>'perdidos' is not null then
      begin
        v_perdidos := (e->>'perdidos')::numeric;
      exception when others then
        raise exception 'Quantidade perdida inválida em "%".', v_nome;
      end;
      if v_perdidos <> trunc(v_perdidos) or v_perdidos < 0 or v_perdidos > v_qtd then
        raise exception 'A quantidade perdida de "%" deve ser um número inteiro de 0 a %.', v_nome, v_qtd;
      end if;
      v_lista := jsonb_set(v_lista, array['-1', 'perdidos'], to_jsonb(v_perdidos));
    end if;
  end loop;
  if jsonb_array_length(v_lista) > 30 then raise exception 'Informe no máximo 30 itens.'; end if;
  return v_lista;
end;
$$;

-- Mensagem da escalação. O @everyone fica no texto também nas edições (sem ele, a marcação some da mensagem); o Discord só
-- notifica ao postar, editar não avisa de novo.
drop function if exists public._escalacao_corpo(public.acoes_agendadas, boolean);
create or replace function public._escalacao_corpo(a public.acoes_agendadas)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_org text := (select nome_organizacao from public.configuracoes where id = 1);
  v_logo text := public._url_imagem('img/logo.png');
  v_qtd int;
  v_nomes text;
  v_itens text;
  r public.acoes;
  v_situacao text;
  v_campos jsonb := '[]'::jsonb;
begin
  select count(*), string_agg(x.n || '. ' || coalesce('<@' || x.discord_id || '>', x.nome) || case when x.responsavel then ' 👑' else '' end, E'\n' order by x.n)
    into v_qtd, v_nomes
    from (select e.*, row_number() over (order by e.responsavel desc, e.id) as n from public.acoes_escalados e where e.agendamento_id = a.id) x;
  select string_agg(e->>'quantidade' || '× ' || (e->>'nome'), E'\n' order by o) into v_itens
    from jsonb_array_elements(a.itens) with ordinality t(e, o);
  if a.status = 'fechada' then select * into r from public.acoes where agendamento_id = a.id; end if;

  v_situacao := case a.status
    when 'aberta' then case when v_qtd >= a.vagas then '🔒 **Vagas preenchidas**' else '🟢 **Inscrições abertas**' end
    when 'andamento' then '⚔️ **Em andamento** desde <t:' || extract(epoch from a.iniciada_em)::bigint || ':t>'
    when 'fechada' then case when r.vitoria then '🏆 **Vitória**' when r.empate then '🤝 **Empate**' else '💀 **Derrota**' end
      || case when r.valor > 0 then ' · 💰 ' || public._formatar_valor(r.valor) else '' end
    else '✖ **Cancelada**' || coalesce(E'\n📝 ' || a.cancelada_motivo, '') end;

  if v_itens is not null then v_campos := jsonb_build_array(public._campo('🎒 O que será usado', v_itens, false)); end if;
  if a.observacao is not null then v_campos := v_campos || jsonb_build_array(public._campo('📝 Observação', a.observacao, false)); end if;

  return jsonb_build_object(
    'content', '@everyone',
    'allowed_mentions', jsonb_build_object('parse', '["everyone"]'::jsonb),
    'embeds', jsonb_build_array(jsonb_build_object(
      'title', left('⚔️ Escalação #' || a.numero || ' — ' || a.nome, 256),
      'color', case a.status when 'aberta' then 2001125 when 'andamento' then 15774258
                             when 'fechada' then case when r.vitoria then 3066993 when r.empate then 15774258 else 16735086 end else 9807270 end,
      'description', left(v_situacao
        || E'\n🕒 ' || case when a.agora then '**Agora** · <t:' || extract(epoch from a.inicio_em)::bigint || ':f>'
                            else '<t:' || extract(epoch from a.inicio_em)::bigint || ':F> (<t:' || extract(epoch from a.inicio_em)::bigint || ':R>)' end
        || E'\n👑 Responsável: ' || coalesce('<@' || a.responsavel_discord_id || '>', a.responsavel_nome)
        || E'\n\n**👥 Escalados (' || v_qtd || '/' || a.vagas || E')**\n' || coalesce(v_nomes, '—'), 4000),
      'fields', v_campos,
      'footer', jsonb_build_object('text', 'Calculadora ' || v_org, 'icon_url', v_logo))),
    'components', case when a.status <> 'aberta' then '[]'::jsonb else jsonb_build_array(jsonb_build_object('type', 1, 'components', jsonb_build_array(
      jsonb_build_object('type', 2, 'style', 3, 'custom_id', 'esc:entrar:' || a.id, 'disabled', v_qtd >= a.vagas,
        'label', case when v_qtd >= a.vagas then 'Vagas preenchidas' else 'Participar (' || v_qtd || '/' || a.vagas || ')' end),
      jsonb_build_object('type', 2, 'style', 4, 'custom_id', 'esc:sair:' || a.id, 'label', 'Sair')))) end);
end;
$$;

-- Posta / edita as mensagens que mudaram (todas, ou só a de p_id). Roda depois de cada mudança pelo site e a cada minuto.
-- As gravações ficam para o fim: não segura a linha enquanto fala com o Discord (os cliques precisam dela).
create or replace function public._escalacoes_discord_sincronizar(p_id uuid default null)
returns int
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_canal text := (select discord_canal_escalacoes from public.configuracoes where id = 1);
  a public.acoes_agendadas;
  s int;
  b jsonb;
  v_feito jsonb := '[]'::jsonb;
  x jsonb;
  v_n int := 0;
begin
  if not pg_try_advisory_xact_lock(hashtext('escalacoes-discord')) then return 0; end if; -- outra sincronização em curso
  for a in
    select * from public.acoes_agendadas g
    where (p_id is null or g.id = p_id) and g.discord_versao is distinct from g.versao
      and (g.discord_msg_id is not null or (v_canal is not null and g.status in ('aberta', 'andamento')))
    order by g.criado_em limit 10
  loop
    s := null;
    b := null;
    begin
      if a.discord_msg_id is null then
        -- nonce: se a resposta se perder, a nova tentativa não duplica a mensagem (nem o @everyone)
        select d.status, d.corpo into s, b from public._discord_api('POST', '/channels/' || v_canal || '/messages',
          public._escalacao_corpo(a) || jsonb_build_object('nonce', 'esc-' || a.numero || '-' || left(a.id::text, 8), 'enforce_nonce', true)) d;
      else
        select d.status, d.corpo into s, b from public._discord_api('PATCH', '/channels/' || a.discord_canal_id || '/messages/' || a.discord_msg_id,
          public._escalacao_corpo(a)) d;
      end if;
    exception when others then
      exit; -- Discord fora do ar: tenta de novo no próximo minuto
    end;
    exit when s = 429;
    v_feito := v_feito || jsonb_build_array(jsonb_build_object('id', a.id, 'versao', a.versao, 'ok', s between 200 and 299 or (s = 404 and a.discord_msg_id is not null),
      'msg', case when s between 200 and 299 then b->>'id' end,
      'erro', case when s between 200 and 299 then null
                   when s = 404 and a.discord_msg_id is not null then 'A mensagem da escalação foi apagada no Discord.'
                   when s = 404 then 'Canal de escalações não encontrado.'
                   when s = 403 then 'O bot não tem permissão no canal de escalações.'
                   when s = 401 then 'Token do bot inválido.'
                   else 'O Discord recusou a mensagem (' || coalesce(s::text, '?') || coalesce(': ' || left(b->>'message', 120), '') || ').' end));
  end loop;

  for x in select e from jsonb_array_elements(v_feito) e loop
    update public.acoes_agendadas set
      discord_msg_id = coalesce(discord_msg_id, x->>'msg'),
      discord_canal_id = case when discord_msg_id is null and x->>'msg' is not null then v_canal else discord_canal_id end,
      discord_versao = case when (x->>'ok')::boolean then (x->>'versao')::int else discord_versao end,
      discord_erro = x->>'erro'
    where id = (x->>'id')::uuid;
    if (x->>'ok')::boolean then v_n := v_n + 1; end if;
  end loop;
  return v_n;
end;
$$;

-- Chamada depois de cada mudança pelo site: um erro no Discord nunca desfaz a mudança.
create or replace function public._escalacao_discord_tentar(p_id uuid)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
begin
  perform public._escalacoes_discord_sincronizar(p_id);
exception when others then
  raise warning 'Escalação no Discord: %', sqlerrm;
end;
$$;

-- Clique em Participar / Sair (chamada só pela Edge Function discord-escalacao, que confere a assinatura do Discord).
-- A linha travada garante a disputa pela última vaga. Devolve a mensagem atualizada ou um aviso só para quem clicou.
create or replace function public.escalacao_clique(p_id uuid, p_acao text, p_discord_id text, p_nome text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
set lock_timeout = '2s'
as $$
declare
  a public.acoes_agendadas;
  e public.acoes_escalados;
begin
  if coalesce(p_discord_id, '') !~ '^\d{17,20}$' or p_acao not in ('entrar', 'sair') then
    return jsonb_build_object('aviso', 'Clique inválido.');
  end if;
  select * into a from public.acoes_agendadas where id = p_id for update;
  if a.id is null then return jsonb_build_object('aviso', 'Esta escalação não existe mais.'); end if;
  if a.status <> 'aberta' then return jsonb_build_object('corpo', public._escalacao_corpo(a)); end if;
  select * into e from public.acoes_escalados where agendamento_id = a.id and discord_id = p_discord_id;
  if p_acao = 'entrar' then
    if e.id is not null then return jsonb_build_object('aviso', '✅ Você já está nesta escalação.'); end if;
    if (select count(*) from public.acoes_escalados where agendamento_id = a.id) >= a.vagas then
      return jsonb_build_object('aviso', '🔒 As vagas já foram preenchidas.');
    end if;
    insert into public.acoes_escalados (agendamento_id, discord_id, nome)
    values (a.id, p_discord_id, coalesce(nullif(left(regexp_replace(btrim(coalesce(p_nome, '')), '\s+', ' ', 'g'), 60), ''), 'Membro'));
  else
    if e.id is null then return jsonb_build_object('aviso', 'Você não está nesta escalação.'); end if;
    if e.responsavel then return jsonb_build_object('aviso', '👑 Você é o responsável por esta ação e não pode sair. Troque o responsável ou cancele pelo site.'); end if;
    delete from public.acoes_escalados where id = e.id;
  end if;
  -- Sem marcar como enviada: a sincronização confirma a mensagem no próximo minuto (dois cliques podem chegar trocados).
  update public.acoes_agendadas set versao = versao + 1 where id = a.id returning * into a;
  return jsonb_build_object('corpo', public._escalacao_corpo(a));
end;
$$;

-- Chave pública do bot, para a Edge Function.
create or replace function public.escalacao_chave_publica()
returns text
language sql stable security definer
set search_path = public
as $$ select discord_chave_publica from public.configuracoes where id = 1; $$;

-- Quem altera, inicia, fecha e cancela: quem agendou, o responsável ou quem tem gerenciar_registros.
create or replace function public._agendamento_pode(a public.acoes_agendadas)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select public.tem_permissao('registrar_acao') and (public.tem_permissao('gerenciar_registros')
    or coalesce(a.vendedor_id = (public._vendedor_atual()).id, false)
    or coalesce(a.responsavel_discord_id = public._discord_id(), false));
$$;

-- Trava o agendamento para alterar, conferindo a permissão e se ainda está aberto ou em andamento.
create or replace function public._agendamento_travar(p_id uuid)
returns public.acoes_agendadas
language plpgsql volatile security definer
set search_path = public
as $$
declare
  a public.acoes_agendadas;
begin
  select * into a from public.acoes_agendadas where id = p_id for update;
  if a.id is null then raise exception 'Agendamento não encontrado.'; end if;
  if not public._agendamento_pode(a) then raise exception 'Só o responsável, quem agendou ou quem gerencia os registros pode alterar esta ação.'; end if;
  if a.status = 'fechada' then raise exception 'Esta ação já foi fechada.'; end if;
  if a.status = 'cancelada' then raise exception 'Esta ação já foi cancelada.'; end if;
  return a;
end;
$$;

-- Agenda uma ação. p_quando nulo = agora. p_responsavel nulo = quem agenda (que já ocupa uma vaga); indicando outro, é
-- ele quem ocupa a vaga. p_participantes: quem já entra escalado.
create or replace function public.agendar_acao(p_nome text, p_vagas int, p_quando timestamptz default null, p_itens jsonb default '[]'::jsonb,
                                               p_observacao text default null, p_responsavel jsonb default null, p_participantes jsonb default '[]'::jsonb)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v public.vendedores;
  v_nome text := regexp_replace(btrim(coalesce(p_nome, '')), '\s+', ' ', 'g');
  v_resp jsonb := public._participantes_limpos(jsonb_build_array(coalesce(p_responsavel, '{}'::jsonb)))->0;
  v_lista jsonb;
  a public.acoes_agendadas;
begin
  v := public._exigir_vendedor();
  if not public.tem_permissao('registrar_acao') then raise exception 'Seu perfil não agenda ações.'; end if;
  if length(v_nome) not between 2 and 60 then raise exception 'Informe o nome da ação (de 2 a 60 caracteres).'; end if;
  if p_vagas is null or p_vagas not between 1 and 100 then raise exception 'Informe de 1 a 100 vagas.'; end if;
  if p_quando is not null and (p_quando < now() - interval '5 minutes' or p_quando > now() + interval '1 year') then
    raise exception 'A data precisa ser futura (até 1 ano). Para uma ação que já começou, use "Agora".';
  end if;
  v_resp := coalesce(v_resp, jsonb_build_object('id', v.discord_id, 'nome', left(coalesce(v.nome_discord, v.nome), 60)));
  v_lista := public._participantes_limpos(jsonb_build_array(v_resp) || case when jsonb_typeof(p_participantes) = 'array' then p_participantes else '[]'::jsonb end);
  if jsonb_array_length(v_lista) > p_vagas then
    raise exception 'São % pessoas (com o responsável) para % vaga(s).', jsonb_array_length(v_lista), p_vagas;
  end if;
  insert into public.acoes_agendadas (nome, vagas, agora, inicio_em, itens, observacao, vendedor_id, vendedor_nome, vendedor_discord_id,
                                      responsavel_discord_id, responsavel_nome)
  values (v_nome, p_vagas, p_quando is null, coalesce(p_quando, now()), public._acao_itens_limpos(p_itens),
          nullif(left(btrim(coalesce(p_observacao, '')), 300), ''), v.id, coalesce(v.nome_discord, v.nome), v.discord_id,
          v_resp->>'id', v_resp->>'nome')
  returning * into a;
  insert into public.acoes_escalados (agendamento_id, discord_id, nome, responsavel)
  select a.id, e->>'id', e->>'nome', o = 1 from jsonb_array_elements(v_lista) with ordinality t(e, o) order by o;
  perform public._escalacao_discord_tentar(a.id);
  select * into a from public.acoes_agendadas where id = a.id;
  return jsonb_build_object('id', a.id, 'numero', a.numero, 'postada', a.discord_msg_id is not null, 'erro', a.discord_erro);
end;
$$;

-- Altera os dados do agendamento. Trocar o responsável tira o antigo da escalação e põe o novo.
create or replace function public.editar_agendamento(p_id uuid, p_nome text, p_vagas int, p_quando timestamptz default null, p_itens jsonb default '[]'::jsonb,
                                                     p_observacao text default null, p_responsavel jsonb default null)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  a public.acoes_agendadas;
  v_nome text := regexp_replace(btrim(coalesce(p_nome, '')), '\s+', ' ', 'g');
  v_resp jsonb := public._participantes_limpos(jsonb_build_array(coalesce(p_responsavel, '{}'::jsonb)))->0;
  v_qtd int;
begin
  a := public._agendamento_travar(p_id);
  if length(v_nome) not between 2 and 60 then raise exception 'Informe o nome da ação (de 2 a 60 caracteres).'; end if;
  if p_vagas is null or p_vagas not between 1 and 100 then raise exception 'Informe de 1 a 100 vagas.'; end if;
  if p_quando is not null and p_quando is distinct from a.inicio_em
     and (p_quando < now() - interval '5 minutes' or p_quando > now() + interval '1 year') then
    raise exception 'A data precisa ser futura (até 1 ano).';
  end if;
  if v_resp is not null and (v_resp->>'id' is distinct from a.responsavel_discord_id
                             or (v_resp->>'id' is null and lower(v_resp->>'nome') <> lower(a.responsavel_nome))) then
    delete from public.acoes_escalados where agendamento_id = a.id and responsavel;
    update public.acoes_escalados set responsavel = true
     where agendamento_id = a.id and (discord_id = v_resp->>'id' or (v_resp->>'id' is null and discord_id is null and lower(nome) = lower(v_resp->>'nome')));
    if not found then
      insert into public.acoes_escalados (agendamento_id, discord_id, nome, responsavel) values (a.id, v_resp->>'id', v_resp->>'nome', true);
    end if;
    a.responsavel_discord_id := v_resp->>'id';
    a.responsavel_nome := v_resp->>'nome';
  end if;
  select count(*) into v_qtd from public.acoes_escalados where agendamento_id = a.id;
  if v_qtd > p_vagas then raise exception 'Já há % escalados: tire alguém antes de reduzir as vagas.', v_qtd; end if;
  update public.acoes_agendadas set nome = v_nome, vagas = p_vagas,
    agora = p_quando is null, inicio_em = coalesce(p_quando, case when a.agora then a.inicio_em else now() end),
    itens = public._acao_itens_limpos(p_itens), observacao = nullif(left(btrim(coalesce(p_observacao, '')), 300), ''),
    responsavel_discord_id = a.responsavel_discord_id, responsavel_nome = a.responsavel_nome, versao = versao + 1
  where id = a.id;
  perform public._escalacao_discord_tentar(a.id);
end;
$$;

-- Inclui (p_membro: {id, nome}) ou tira (p_escalado) alguém da escalação pelo site, com ela aberta ou em andamento.
create or replace function public.escalar_pessoa(p_id uuid, p_membro jsonb default null, p_escalado bigint default null)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  a public.acoes_agendadas;
  v_m jsonb;
begin
  a := public._agendamento_travar(p_id);
  if p_escalado is not null then
    if exists (select 1 from public.acoes_escalados where id = p_escalado and agendamento_id = a.id and responsavel) then
      raise exception 'O responsável faz parte da ação. Para trocar, edite o agendamento.';
    end if;
    delete from public.acoes_escalados where id = p_escalado and agendamento_id = a.id;
    if not found then raise exception 'Esta pessoa não está mais na escalação.'; end if;
  else
    v_m := public._participantes_limpos(jsonb_build_array(coalesce(p_membro, '{}'::jsonb)))->0;
    if v_m is null then raise exception 'Informe quem entra na escalação.'; end if;
    if (select count(*) from public.acoes_escalados where agendamento_id = a.id) >= a.vagas then
      raise exception 'As vagas já foram preenchidas.';
    end if;
    insert into public.acoes_escalados (agendamento_id, discord_id, nome) values (a.id, v_m->>'id', v_m->>'nome') on conflict do nothing;
    if not found then raise exception '% já está na escalação.', v_m->>'nome'; end if;
  end if;
  update public.acoes_agendadas set versao = versao + 1 where id = a.id;
  perform public._escalacao_discord_tentar(a.id);
end;
$$;

-- Encerra as inscrições: a ação começou.
create or replace function public.iniciar_acao(p_id uuid)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  a public.acoes_agendadas;
begin
  a := public._agendamento_travar(p_id);
  if a.status <> 'aberta' then raise exception 'Esta ação já foi iniciada.'; end if;
  update public.acoes_agendadas set status = 'andamento', iniciada_em = now(), versao = versao + 1 where id = a.id;
  perform public._escalacao_discord_tentar(a.id);
end;
$$;

create or replace function public.cancelar_agendamento(p_id uuid, p_motivo text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  a public.acoes_agendadas;
  v_motivo text := btrim(coalesce(p_motivo, ''));
begin
  a := public._agendamento_travar(p_id);
  if length(v_motivo) not between 3 and 300 then raise exception 'Informe o motivo do cancelamento (de 3 a 300 caracteres).'; end if;
  update public.acoes_agendadas set status = 'cancelada', cancelada_motivo = v_motivo, encerrada_em = now(), encerrada_por = public._nome_logado(),
    versao = versao + 1 where id = a.id;
  perform public._escalacao_discord_tentar(a.id);
end;
$$;

-- Fecha a ação: informa o resultado e gera o registro (relatório, bônus e aviso no canal de ações). O registro sai em nome
-- de quem agendou; o bônus é dividido entre os escalados. p_itens: o que foi mesmo usado, com o custo e os perdidos
-- (sem informar os perdidos: tudo, se o item é perdido neste resultado, ou nada).
create or replace function public.fechar_acao(p_id uuid, p_resultado text, p_valor numeric, p_itens jsonb default '[]'::jsonb, p_observacao text default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  g public.acoes_agendadas;
  a public.acoes;
  v_valor numeric := round(coalesce(p_valor, 0)); -- sem centavos
  v_pct numeric := coalesce((select percentual_bonus_acao from public.configuracoes where id = 1), 0);
  v_itens jsonb;
  v_part jsonb;
  v_outro boolean;
begin
  g := public._agendamento_travar(p_id);
  if p_resultado is null or p_resultado not in ('vitoria', 'empate', 'derrota') then raise exception 'Informe se a ação foi vitória, empate ou derrota.'; end if;
  if v_valor < 0 or v_valor > 99999999999999 then raise exception 'Dinheiro ganho inválido.'; end if;
  -- itens com os perdidos e o craft deles (o do produto na hora do fechamento)
  select coalesce(jsonb_agg((x.e - 'perde') || jsonb_build_object('perdidos', x.perdidos,
                            'craft', public._craft_total(coalesce(p.craft, '[]'::jsonb), x.perdidos)) order by x.o), '[]'::jsonb)
    into v_itens
    from (select e, o, coalesce((e->>'perdidos')::numeric, case when e->'perde' ? p_resultado then (e->>'quantidade')::numeric else 0 end) as perdidos
          from jsonb_array_elements(public._acao_itens_limpos(p_itens)) with ordinality t(e, o)) x
    left join public.produtos p on p.id = (x.e->>'produto_id')::uuid;
  select jsonb_agg(jsonb_build_object('id', x.discord_id, 'nome', x.nome) order by x.responsavel desc, x.id) into v_part
    from public.acoes_escalados x where x.agendamento_id = g.id;
  v_outro := g.responsavel_discord_id is distinct from g.vendedor_discord_id;
  insert into public.acoes (nome, vitoria, empate, valor, observacao, percentual, bonus, vendedor_id, vendedor_nome, participantes,
                            responsavel_discord_id, responsavel_nome, itens, custo, agendamento_id, criado_em)
  values (g.nome, p_resultado = 'vitoria', p_resultado = 'empate', v_valor, nullif(left(btrim(coalesce(p_observacao, '')), 300), ''), v_pct, round(v_valor * v_pct),
          g.vendedor_id, g.vendedor_nome, v_part, case when v_outro then g.responsavel_discord_id end, case when v_outro then g.responsavel_nome end,
          v_itens, (select coalesce(sum((e->>'perdidos')::numeric * (e->>'custo')::numeric), 0) from jsonb_array_elements(v_itens) e), g.id,
          case when g.ja_feita then g.inicio_em else now() end)
  returning * into a;
  update public.acoes_agendadas set status = 'fechada', iniciada_em = coalesce(iniciada_em, now()), encerrada_em = now(), encerrada_por = public._nome_logado(),
    versao = versao + 1 where id = g.id;
  perform public._notificar_registro('acao', a.id);
  perform public._escalacao_discord_tentar(g.id);
  return jsonb_build_object('id', a.id, 'numero', a.numero, 'bonus', a.bonus, 'custo', a.custo, 'lucro', a.valor - a.custo,
    'participantes', (select count(*) from public._acao_partes_de(a)), 'parte', (select min(parte) from public._acao_partes_de(a)));
end;
$$;

-- Registra uma ação que já aconteceu, sem escalação agendada: cria o agendamento e já fecha com o resultado, sem postar
-- escalação no Discord (o aviso no canal de ações sai normalmente). p_quando nulo = agora; só vale data da semana atual,
-- porque o bônus conta na semana em que a ação aconteceu e as anteriores já fecharam. p_responsavel nulo = quem registra.
create or replace function public.registrar_acao_feita(p_nome text, p_resultado text, p_valor numeric, p_quando timestamptz default null,
                                                       p_itens jsonb default '[]'::jsonb, p_observacao text default null,
                                                       p_responsavel jsonb default null, p_participantes jsonb default '[]'::jsonb)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v public.vendedores;
  v_nome text := regexp_replace(btrim(coalesce(p_nome, '')), '\s+', ' ', 'g');
  v_resp jsonb := public._participantes_limpos(jsonb_build_array(coalesce(p_responsavel, '{}'::jsonb)))->0;
  v_lista jsonb;
  v_ini date := public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date);
  v_id uuid;
begin
  v := public._exigir_vendedor();
  if not public.tem_permissao('registrar_acao') then raise exception 'Seu perfil não registra ações.'; end if;
  if length(v_nome) not between 2 and 60 then raise exception 'Informe o nome da ação (de 2 a 60 caracteres).'; end if;
  if p_quando > now() + interval '5 minutes' then raise exception 'A ação ainda não aconteceu: para uma data futura, agende.'; end if;
  if (p_quando at time zone 'America/Sao_Paulo')::date < v_ini then
    raise exception 'Só dá para registrar ações desta semana (desde %). Para contar uma mais antiga nesta semana, deixe a data vazia.', to_char(v_ini, 'DD/MM');
  end if;
  v_resp := coalesce(v_resp, jsonb_build_object('id', v.discord_id, 'nome', left(coalesce(v.nome_discord, v.nome), 60)));
  v_lista := public._participantes_limpos(jsonb_build_array(v_resp) || case when jsonb_typeof(p_participantes) = 'array' then p_participantes else '[]'::jsonb end);
  if jsonb_array_length(v_lista) > 100 then raise exception 'No máximo 100 participantes.'; end if;
  insert into public.acoes_agendadas (nome, status, vagas, inicio_em, iniciada_em, ja_feita, vendedor_id, vendedor_nome, vendedor_discord_id,
                                      responsavel_discord_id, responsavel_nome)
  values (v_nome, 'andamento', jsonb_array_length(v_lista), least(coalesce(p_quando, now()), now()), least(coalesce(p_quando, now()), now()), true,
          v.id, coalesce(v.nome_discord, v.nome), v.discord_id, v_resp->>'id', v_resp->>'nome')
  returning id into v_id;
  insert into public.acoes_escalados (agendamento_id, discord_id, nome, responsavel)
  select v_id, e->>'id', e->>'nome', o = 1 from jsonb_array_elements(v_lista) with ordinality t(e, o) order by o;
  return public.fechar_acao(v_id, p_resultado, p_valor, p_itens, p_observacao);
end;
$$;

-- Agendamentos abertos e em andamento, com os escalados.
create or replace function public.agendamentos_lista()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public.tem_permissao('registrar_acao') then raise exception 'Seu perfil não tem acesso às ações.'; end if;
  return jsonb_build_object(
    'canal', (select discord_canal_escalacoes is not null from public.configuracoes where id = 1),
    'lista', coalesce((
      select jsonb_agg(jsonb_build_object('id', a.id, 'numero', a.numero, 'nome', a.nome, 'status', a.status, 'vagas', a.vagas, 'agora', a.agora,
          'inicio_em', a.inicio_em, 'itens', a.itens, 'observacao', a.observacao, 'vendedor_nome', a.vendedor_nome,
          'responsavel', jsonb_build_object('id', a.responsavel_discord_id, 'nome', a.responsavel_nome), 'postada', a.discord_msg_id is not null,
          'erro', a.discord_erro, 'pode', public._agendamento_pode(a),
          'escalados', (select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'discord_id', e.discord_id, 'nome', e.nome, 'responsavel', e.responsavel)
                                                  order by e.responsavel desc, e.id), '[]'::jsonb)
                        from public.acoes_escalados e where e.agendamento_id = a.id))
        order by a.status = 'aberta', a.inicio_em)
      from public.acoes_agendadas a where a.status in ('aberta', 'andamento')), '[]'::jsonb));
end;
$$;

-- Sugestões de itens: produtos ativos (com o último custo usado) e itens já digitados.
create or replace function public.acao_itens_opcoes()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public.tem_permissao('registrar_acao') then raise exception 'Seu perfil não tem acesso às ações.'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('nome', x.nome, 'custo', x.custo, 'perde', x.perde, 'fabricado', x.fabricado) order by lower(x.nome))
    from (
      select p.nome, coalesce(i.custo, 0) as custo, coalesce(i.perde, '{vitoria,empate,derrota}') as perde, p.craft <> '[]'::jsonb as fabricado
      from public.produtos p left join public.acoes_itens i on i.chave = public._chave_produto(p.nome)
      where p.ativo and not p.servico
      union all
      select i.nome, i.custo, i.perde, false from public.acoes_itens i
      where not exists (select 1 from public.produtos p where public._chave_produto(p.nome) = i.chave and not p.servico)
    ) x), '[]'::jsonb);
end;
$$;

-- Mensagem de teste no canal de escalações (aba DEV). Não marca ninguém.
create or replace function public.testar_canal_escalacoes(p_canal text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  s int;
  b jsonb;
begin
  if not public._e_dev() then raise exception 'Só o DEV pode configurar o Discord.'; end if;
  if coalesce(p_canal, '') !~ '^\d{17,20}$' then raise exception 'ID do canal inválido: deve ter de 17 a 20 números.'; end if;
  select d.status, d.corpo into s, b from public._discord_api('POST', '/channels/' || p_canal || '/messages',
    jsonb_build_object('content', '✅ Canal de escalações configurado na calculadora.', 'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb))) d;
  if s is null or s not between 200 and 299 then
    raise exception 'O bot não conseguiu postar no canal (%).', coalesce(b->>'message', s::text, 'sem resposta');
  end if;
end;
$$;

-- Liga os botões, em dois passos (o Discord testa o endereço durante o passo 2, e a chave precisa já estar gravada):
-- 1 = lê a chave pública do bot e grava; 2 = cadastra o endereço da Edge Function como Interactions Endpoint do bot.
create or replace function public.ativar_botoes_escalacao(p_passo int)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_url text := rtrim((select supabase_url from public.configuracoes where id = 1), '/') || '/functions/v1/discord-escalacao';
  s int;
  b jsonb;
begin
  if not public._e_dev() then raise exception 'Só o DEV pode configurar o Discord.'; end if;
  select d.status, d.corpo into s, b from public._discord_api('GET', '/applications/@me') d;
  if s is distinct from 200 then raise exception 'O Discord não respondeu sobre o bot (%). Confira o token.', coalesce(b->>'message', s::text, 'sem resposta'); end if;
  if nullif(b->>'interactions_endpoint_url', '') is not null and b->>'interactions_endpoint_url' <> v_url then
    raise exception 'Este bot já envia os botões para outro endereço (%). Nada foi alterado.', b->>'interactions_endpoint_url';
  end if;
  if p_passo = 1 then
    update public.configuracoes set discord_chave_publica = b->>'verify_key' where id = 1;
  elsif b->>'interactions_endpoint_url' is distinct from v_url then
    select d.status, d.corpo into s, b from public._discord_api('PATCH', '/applications/@me', jsonb_build_object('interactions_endpoint_url', v_url)) d;
    if s is distinct from 200 then
      raise exception 'O Discord não aceitou o endereço dos botões (%). A função discord-escalacao está publicada?',
        coalesce(b->'errors'->'interactions_endpoint_url'->'_errors'->0->>'message', b->>'message', s::text, 'sem resposta');
    end if;
  end if;
end;
$$;

revoke execute on function public._acao_itens_limpos(jsonb) from public, anon, authenticated;
revoke execute on function public._escalacao_corpo(public.acoes_agendadas) from public, anon, authenticated;
revoke execute on function public._escalacoes_discord_sincronizar(uuid) from public, anon, authenticated;
revoke execute on function public._escalacao_discord_tentar(uuid) from public, anon, authenticated;
revoke execute on function public._agendamento_pode(public.acoes_agendadas) from public, anon, authenticated;
revoke execute on function public._agendamento_travar(uuid) from public, anon, authenticated;
revoke execute on function public.escalacao_clique(uuid, text, text, text) from public, anon, authenticated;
revoke execute on function public.escalacao_chave_publica() from public, anon, authenticated;
grant execute on function public.escalacao_clique(uuid, text, text, text) to service_role;
grant execute on function public.escalacao_chave_publica() to service_role;
revoke execute on function public.agendar_acao(text, int, timestamptz, jsonb, text, jsonb, jsonb) from public, anon;
revoke execute on function public.editar_agendamento(uuid, text, int, timestamptz, jsonb, text, jsonb) from public, anon;
revoke execute on function public.escalar_pessoa(uuid, jsonb, bigint) from public, anon;
revoke execute on function public.iniciar_acao(uuid) from public, anon;
revoke execute on function public.cancelar_agendamento(uuid, text) from public, anon;
revoke execute on function public.fechar_acao(uuid, text, numeric, jsonb, text) from public, anon;
revoke execute on function public.agendamentos_lista() from public, anon;
revoke execute on function public.acao_itens_opcoes() from public, anon;
revoke execute on function public.testar_canal_escalacoes(text) from public, anon;
revoke execute on function public.ativar_botoes_escalacao(int) from public, anon;
grant execute on function public.agendar_acao(text, int, timestamptz, jsonb, text, jsonb, jsonb) to authenticated;
grant execute on function public.editar_agendamento(uuid, text, int, timestamptz, jsonb, text, jsonb) to authenticated;
grant execute on function public.escalar_pessoa(uuid, jsonb, bigint) to authenticated;
grant execute on function public.iniciar_acao(uuid) to authenticated;
grant execute on function public.cancelar_agendamento(uuid, text) to authenticated;
grant execute on function public.fechar_acao(uuid, text, numeric, jsonb, text) to authenticated;
revoke execute on function public.registrar_acao_feita(text, text, numeric, timestamptz, jsonb, text, jsonb, jsonb) from public, anon;
grant execute on function public.registrar_acao_feita(text, text, numeric, timestamptz, jsonb, text, jsonb, jsonb) to authenticated;
grant execute on function public.agendamentos_lista() to authenticated;
grant execute on function public.acao_itens_opcoes() to authenticated;
grant execute on function public.testar_canal_escalacoes(text) to authenticated;
grant execute on function public.ativar_botoes_escalacao(int) to authenticated;

-- Percentual da lavagem para membro (Gestão → Organização), nunca abaixo do custo (máquina ativa mais cara + secagem). É o que
-- se desconta do dinheiro sujo do P1 para chegar ao dinheiro limpo.
create or replace function public._taxa_lavagem_membro()
returns numeric
language sql stable security definer
set search_path = public
as $$
  select greatest(coalesce((select percentual_membro from public.configuracoes where id = 1), 0),
                  round(100 - (100 - t.maquina) * (100 - t.secagem) / 100, 2))
  from (select coalesce((select max(m.taxa) from public.maquinas m where m.tipo = 'lavagem' and m.ativo),
                        (select max(p.taxa_maquina) from public.produtos p where p.servico and p.ativo), 0) as maquina,
               coalesce((select max(p.taxa_secagem) from public.produtos p where p.servico and p.ativo), 0) as secagem) t;
$$;
revoke execute on function public._taxa_lavagem_membro() from public, anon, authenticated;

-- Põe o dinheiro sujo de uma entrada de P1 no fim da fila de lavagem (primeiro serviço ativo). Devolve o número da lavagem, ou
-- nulo se não há dinheiro ou serviço de lavagem ativo.
create or replace function public._lavagem_da_meta_p1(p_meta uuid)
returns bigint
language plpgsql volatile security definer
set search_path = public
as $$
declare
  m public.metas_p1;
  p public.produtos;
  v_plano jsonb;
  v_taxa_lav numeric;
  s record;
  v_nome text;
  v_numero bigint;
begin
  select * into m from public.metas_p1 where id = p_meta;
  if m.id is null or m.valor <= 0 then return null; end if;
  if exists (select 1 from public.lavagens where meta_p1_id = m.id and status <> 'cancelada') then return null; end if;
  select * into p from public.produtos where servico and ativo order by ordem, nome limit 1;
  if p.id is null then return null; end if;
  v_plano := public._plano_maquinas('lavagem', m.valor);
  v_taxa_lav := coalesce((v_plano->>'taxa')::numeric, p.taxa_maquina);
  select * into s from public._calculo_servico(m.valor, v_taxa_lav, p.taxa_secagem, m.percentual_lavagem, true);
  v_nome := left(regexp_replace(btrim(coalesce(m.p1_nome, m.vendedor_nome)), '\s+', ' ', 'g'), 60);
  if length(v_nome) < 2 then v_nome := v_nome || ' (P1)'; end if;
  insert into public.lavagens (produto_id, produto_nome, nome, id_cliente, valor, membro, membro_discord_id, taxa_membro, observacao,
                               taxa_lavagem, taxa_secagem, taxa_cliente, valor_lavagem, valor_secagem, valor_organizacao, valor_cliente,
                               minutos, lotes, materiais, posicao, criado_por_id, criado_por_nome, meta_p1_id, meta_p1_numero)
  values (p.id, p.nome, v_nome, 'P1 #' || m.numero, m.valor, true, m.p1_discord_id, m.percentual_lavagem, m.observacao,
          round(v_taxa_lav, 2), p.taxa_secagem, greatest(m.percentual_lavagem, public._taxa_custo(m.valor, s.valor_maquina, s.valor_secagem)),
          s.valor_maquina, s.valor_secagem, s.valor_organizacao, s.valor_cliente,
          coalesce((v_plano->>'duracao')::numeric, case when p.minutos_por_10mil > 0 then round(m.valor / 10000 * p.minutos_por_10mil, 2) end),
          coalesce((v_plano->>'lotes')::int, 1), public._craft_total(p.craft, round(m.valor / nullif(p.preco_sem_parceria, 0))),
          coalesce((select max(posicao) from public.lavagens), 0) + 1, m.vendedor_id, m.vendedor_nome, m.id, m.numero)
  returning numero into v_numero;
  return v_numero;
end;
$$;
revoke execute on function public._lavagem_da_meta_p1(uuid) from public, anon, authenticated;

-- Registra uma entrada da meta de P1: o dinheiro sujo e o que o P1 usou e perdeu dos itens da facção que estão com ele.
-- p_p1: o P1 da entrada, {id (Discord, opcional), nome}; o bônus vai para ele. p_itens: [{id, usados, perdidos}], até o saldo dele.
-- Valor 0 só com itens (ex.: perdeu tudo). Os textos de itens pegos e perdidos são da versão antiga da página.
drop function if exists public.registrar_meta_p1(text, text, numeric, text);
drop function if exists public.registrar_meta_p1(text, text, numeric, text, jsonb);
create or replace function public.registrar_meta_p1(p_valor numeric, p_observacao text default null, p_p1 jsonb default null, p_itens jsonb default null,
                                                    p_itens_pegos text default null, p_itens_perdidos text default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_vendedor public.vendedores;
  v_pegos text := nullif(left(btrim(coalesce(p_itens_pegos, '')), 500), '');
  v_perdidos text := nullif(left(btrim(coalesce(p_itens_perdidos, '')), 500), '');
  v_valor numeric := round(coalesce(p_valor, 0)); -- sem centavos
  v_pct numeric := coalesce((select percentual_bonus_p1 from public.configuracoes where id = 1), 0);
  v_p1 jsonb := public._participantes_limpos(jsonb_build_array(coalesce(p_p1, '{}'::jsonb)))->0;
  v_chave text;
  v_usou numeric;
  v_perdeu numeric;
  v_lavagem numeric := public._taxa_lavagem_membro();
  v_custo numeric := 0; -- itens usados e perdidos, pelo preço médio das retiradas
  v_fila bigint; -- número da lavagem criada
  v_bonus numeric;
  v_ids text[] := '{}';
  v_itens jsonb := '[]'::jsonb;
  e jsonb;
  x record;
  m public.metas_p1;
begin
  v_vendedor := public._exigir_vendedor();
  if not public.tem_permissao('registrar_p1') then raise exception 'Seu perfil não registra metas de P1.'; end if;
  if v_p1 is null then raise exception 'Informe o P1 (o membro que fez a entrada).'; end if;
  if jsonb_typeof(coalesce(p_itens, '[]'::jsonb)) <> 'array' then raise exception 'Itens inválidos.'; end if;

  -- Uma movimentação de itens por vez: duas ao mesmo tempo não passam do saldo.
  perform pg_advisory_xact_lock(hashtext('itens_p1'));
  select p.chave into v_chave from public._acao_partes(null, null, jsonb_build_array(v_p1), 0) p limit 1;
  for e in select y from jsonb_array_elements(coalesce(p_itens, '[]'::jsonb)) y loop
    if coalesce(e->>'usados', '0') !~ '^[0-9]{1,6}$' or coalesce(e->>'perdidos', '0') !~ '^[0-9]{1,6}$' then
      raise exception 'As quantidades usadas e perdidas devem ser números inteiros.';
    end if;
    v_usou := coalesce(e->>'usados', '0')::numeric;
    v_perdeu := coalesce(e->>'perdidos', '0')::numeric;
    continue when v_usou + v_perdeu = 0;
    if e->>'id' = any (v_ids) then raise exception 'Há um item repetido.'; end if;
    v_ids := v_ids || (e->>'id');
    select * into x from public._p1_itens_resumo('-infinity', 'infinity') z where z.chave = v_chave and z.item = e->>'id';
    if not found or x.saldo <= 0 then raise exception 'Um dos itens não está com %. Registre a retirada antes.', v_p1->>'nome'; end if;
    if v_usou + v_perdeu > x.saldo then
      raise exception '% só tem % de "%": usados + perdidos somam %.', v_p1->>'nome', x.saldo, x.item_nome, v_usou + v_perdeu;
    end if;
    v_custo := v_custo + round((v_usou + v_perdeu) * x.valor_saldo / x.saldo);
    v_itens := v_itens || jsonb_build_object('id', x.item, 'nome', x.item_nome, 'preco', round(x.valor_saldo / x.saldo), 'usados', v_usou, 'perdidos', v_perdeu);
  end loop;
  if v_valor < 0 or v_valor > 99999999999999 or (v_valor = 0 and jsonb_array_length(v_itens) = 0) then
    raise exception 'Informe o dinheiro sujo ganho ou os itens usados e perdidos.';
  end if;

  -- Dinheiro sujo - lavagem de membro - custo dos itens = dinheiro limpo; o bônus é o percentual dele.
  v_bonus := round((round(v_valor * (100 - v_lavagem) / 100) - v_custo) * v_pct);
  insert into public.metas_p1 (itens_pegos, itens_perdidos, itens, valor, percentual_lavagem, custo_itens, observacao, percentual, bonus, vendedor_id, vendedor_nome, p1_discord_id, p1_nome)
  values (v_pegos, v_perdidos, v_itens, v_valor, v_lavagem, v_custo, nullif(left(btrim(coalesce(p_observacao, '')), 300), ''), v_pct, v_bonus,
          v_vendedor.id, coalesce(v_vendedor.nome_discord, v_vendedor.nome), v_p1->>'id', v_p1->>'nome')
  returning * into m;
  v_fila := public._lavagem_da_meta_p1(m.id); -- o dinheiro sujo vai para a fila de lavagem
  perform public._notificar_registro('p1', m.id);
  if v_fila is not null then perform public._lavagens_discord_tentar(); end if;
  return jsonb_build_object('id', m.id, 'numero', m.numero, 'bonus', m.bonus, 'percentual', m.percentual, 'p1', m.p1_nome, 'lavagem', v_fila,
                            'deposito', round(m.valor * (100 - m.percentual_lavagem) / 100)); -- todo o dinheiro limpo; o bônus sai no fechamento
end;
$$;

-- Registra os produtos da facção que o P1 pegou: p_itens [{id, quantidade}]. O preço é o do cadastro, e a soma da semana
-- (segunda a domingo) de cada P1 não passa de configuracoes.limite_itens_p1 (0 = sem limite).
create or replace function public.registrar_retirada_p1(p_itens jsonb, p_p1 jsonb, p_observacao text default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_vendedor public.vendedores;
  v_p1 jsonb := public._participantes_limpos(jsonb_build_array(coalesce(p_p1, '{}'::jsonb)))->0;
  v_ini date := public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date);
  v_limite numeric := coalesce((select limite_itens_p1 from public.configuracoes where id = 1), 0);
  v_chave text;
  v_usado numeric;
  v_total numeric := 0;
  v_qtd numeric;
  v_lista jsonb := '[]'::jsonb;
  v_ids uuid[] := '{}';
  e jsonb;
  i public.p1_itens;
  t public.p1_retiradas;
begin
  v_vendedor := public._exigir_vendedor();
  if not public.tem_permissao('registrar_p1') then raise exception 'Seu perfil não registra metas de P1.'; end if;
  if v_p1 is null then raise exception 'Informe o P1 (o membro que pegou os itens).'; end if;
  if jsonb_typeof(p_itens) is distinct from 'array' or jsonb_array_length(p_itens) = 0 then raise exception 'Informe a quantidade de pelo menos um item.'; end if;
  for e in select x from jsonb_array_elements(p_itens) x loop
    i := null;
    select * into i from public.p1_itens where id::text = e->>'id' and ativo;
    if i.id is null then raise exception 'Um dos itens não está mais disponível. Atualize a página.'; end if;
    if i.id = any (v_ids) then raise exception 'O item "%" está repetido.', i.nome; end if;
    if coalesce(e->>'quantidade', '') !~ '^[1-9][0-9]{0,5}$' then
      raise exception 'A quantidade de "%" deve ser um número inteiro de 1 a 999.999.', i.nome;
    end if;
    v_qtd := (e->>'quantidade')::numeric;
    v_ids := v_ids || i.id;
    v_total := v_total + v_qtd * i.preco;
    v_lista := v_lista || jsonb_build_object('id', i.id, 'nome', i.nome, 'quantidade', v_qtd, 'preco', i.preco);
  end loop;

  -- Uma movimentação de itens por vez: duas ao mesmo tempo não passam do limite.
  perform pg_advisory_xact_lock(hashtext('itens_p1'));
  select p.chave into v_chave from public._acao_partes(null, null, jsonb_build_array(v_p1), 0) p limit 1;
  select coalesce(sum(x.valor), 0) into v_usado
    from public._p1_retiradas_de(v_ini::timestamp at time zone 'America/Sao_Paulo', (v_ini + 7)::timestamp at time zone 'America/Sao_Paulo') x
    where x.chave = v_chave;
  if v_limite > 0 and v_usado + v_total > v_limite then
    raise exception 'Passa do limite semanal de % em itens: % já pegou %, então ainda pode pegar %. Esta retirada soma %.',
      public._formatar_valor(v_limite), v_p1->>'nome', public._formatar_valor(v_usado),
      public._formatar_valor(greatest(v_limite - v_usado, 0)), public._formatar_valor(v_total);
  end if;

  insert into public.p1_retiradas (p1_discord_id, p1_nome, itens, valor, observacao, vendedor_id, vendedor_nome)
  values (v_p1->>'id', v_p1->>'nome', v_lista, v_total, nullif(left(btrim(coalesce(p_observacao, '')), 300), ''),
          v_vendedor.id, coalesce(v_vendedor.nome_discord, v_vendedor.nome))
  returning * into t;
  perform public._notificar_registro('retirada', t.id);
  return jsonb_build_object('id', t.id, 'numero', t.numero, 'valor', t.valor, 'p1', t.p1_nome, 'pego', v_usado + v_total, 'limite', v_limite);
end;
$$;

-- Situação de cada P1 na semana de p_dia (vazio = a atual): dinheiro sujo entregue × meta, itens pegos × limite e a conta dos
-- itens (retirados, usados, perdidos e o que ainda está com ele).
create or replace function public.p1_semana(p_dia date default null)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_ini date := public._inicio_semana(coalesce(p_dia, (now() at time zone 'America/Sao_Paulo')::date));
  v_de timestamptz := v_ini::timestamp at time zone 'America/Sao_Paulo';
  v_ate timestamptz := (v_ini + 7)::timestamp at time zone 'America/Sao_Paulo';
begin
  if not public.tem_permissao('registrar_p1') then raise exception 'Seu perfil não vê as metas de P1.'; end if;
  return (
    with ip as (select * from public._p1_itens_pessoas(v_de, v_ate)),
    x as (
      select m.chave, m.discord_id, m.nome, m.valor as entregue, 0::numeric as pego, m.limpo, m.parte as bonus from public._metas_p1_partes(v_de, v_ate) m
      union all
      select t.chave, t.discord_id, t.nome, 0, t.valor, 0, 0 from public._p1_retiradas_de(v_de, v_ate) t
      union all -- quem só tem itens de semanas anteriores também aparece
      select i.chave, i.discord_id, i.nome, 0, 0, 0, 0 from ip i
    ),
    y as (
      select x.chave, max(x.discord_id) as discord_id, max(x.nome) as nome, sum(x.entregue) as entregue, sum(x.pego) as pego, sum(x.limpo) as limpo, sum(x.bonus) as bonus,
             coalesce((select ip.itens from ip where ip.chave = x.chave), '[]'::jsonb) as itens,
             coalesce((select ip.valor_saldo from ip where ip.chave = x.chave), 0) as pendente
      from x group by x.chave
    )
    select jsonb_build_object('inicio', v_ini, 'fim', v_ini + 6, 'meta', coalesce(c.meta_p1, 0), 'limite', coalesce(c.limite_itens_p1, 0),
      'pessoas', coalesce((select jsonb_agg(jsonb_build_object('id', y.discord_id, 'nome', y.nome, 'entregue', y.entregue, 'pego', y.pego, 'limpo', y.limpo, 'bonus', y.bonus,
                                                              'itens', y.itens, 'pendente', y.pendente)
                                            order by y.entregue desc, y.pego desc, y.nome) from y), '[]'::jsonb))
    from public.configuracoes c where c.id = 1);
end;
$$;

revoke execute on function public.registrar_retirada_p1(jsonb, jsonb, text) from public, anon;
revoke execute on function public.p1_semana(date) from public, anon;
grant execute on function public.registrar_retirada_p1(jsonb, jsonb, text) to authenticated;
grant execute on function public.p1_semana(date) to authenticated;

-- Cancela uma ação (p_tipo 'acao'), meta de P1 ('p1') ou retirada de itens de P1 ('retirada'), com motivo: sai do relatório e do pagamento.
-- Como na venda, não dá para cancelar depois que o pagamento da semana de quem registrou foi feito.
create or replace function public.cancelar_registro(p_tipo text, p_id uuid, p_motivo text)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_motivo text := btrim(coalesce(p_motivo, ''));
  v_vendedor uuid;
  v_nome text;
  v_numero bigint;
  v_criado timestamptz;
  v_ini date;
  pg public.pagamentos;
  v_lav public.lavagens; -- lavagem do dinheiro sujo da entrada de P1
begin
  if not public.tem_permissao('gerenciar_registros')
     or not public.tem_permissao(case when p_tipo = 'acao' then 'registrar_acao' else 'registrar_p1' end) then
    raise exception 'Você não tem permissão para cancelar estes registros.';
  end if;
  if length(v_motivo) < 3 then raise exception 'Informe o motivo do cancelamento.'; end if;
  if length(v_motivo) > 300 then raise exception 'O motivo pode ter no máximo 300 caracteres.'; end if;
  -- Retirada de P1: não entra no pagamento; sai do custo, do limite e do que está com o P1 (só se ele ainda não usou nem perdeu).
  if p_tipo = 'retirada' then
    perform pg_advisory_xact_lock(hashtext('itens_p1'));
    update public.p1_retiradas set cancelada = true, cancelada_em = now(), cancelada_motivo = v_motivo, cancelada_por = public._nome_logado()
      where id = p_id and not cancelada;
    if not found then raise exception 'Registro não encontrado ou já cancelado.'; end if;
    if exists (select 1 from public.p1_retiradas t
               cross join lateral public._acao_partes(null, null, jsonb_build_array(jsonb_build_object('id', t.p1_discord_id, 'nome', t.p1_nome)), 0) p
               join public._p1_itens_resumo('-infinity', 'infinity') z on z.chave = p.chave and z.saldo < 0
               where t.id = p_id) then
      raise exception 'Parte destes itens já foi usada ou perdida em uma entrada. Cancele a entrada antes.';
    end if;
    return;
  end if;
  if p_tipo = 'acao' then
    select vendedor_id, vendedor_nome, numero, criado_em into v_vendedor, v_nome, v_numero, v_criado from public.acoes where id = p_id and not cancelada;
  elsif p_tipo = 'p1' then
    select vendedor_id, vendedor_nome, numero, criado_em into v_vendedor, v_nome, v_numero, v_criado from public.metas_p1 where id = p_id and not cancelada;
  else
    raise exception 'Tipo de registro inválido.';
  end if;
  if v_numero is null then raise exception 'Registro não encontrado ou já cancelado.'; end if;

  v_ini := public._inicio_semana((v_criado at time zone 'America/Sao_Paulo')::date);
  perform pg_advisory_xact_lock(hashtext('pagamento:' || coalesce(v_vendedor::text, '') || ':' || v_ini::text));
  if p_tipo = 'acao' then
    -- Ação: o bônus foi dividido; bloqueia se qualquer um que recebeu parte já foi pago na semana.
    select pg2.* into pg
    from public.acoes a
    cross join lateral public._acao_partes_de(a) pt
    join public.pagamentos pg2 on pg2.semana_inicio = v_ini
      and (pg2.chave = pt.chave or (pt.vendedor_id is not null and pg2.vendedor_id = pt.vendedor_id)
           or (pt.discord_id is not null and pg2.discord_id = pt.discord_id))
    where a.id = p_id
    order by pg2.pago_em desc limit 1;
    if pg.id is not null then v_nome := pg.vendedor_nome; end if;
  else
    -- Meta de P1: bloqueia se quem recebeu o bônus (o P1, ou quem registrou nas antigas) já foi pago na semana.
    select pg2.* into pg
    from public.metas_p1 m
    cross join lateral public._acao_partes(
      case when m.p1_nome is null then m.vendedor_id end, case when m.p1_nome is null then m.vendedor_nome end,
      case when m.p1_nome is null then '[]'::jsonb else jsonb_build_array(jsonb_build_object('id', m.p1_discord_id, 'nome', m.p1_nome)) end,
      m.bonus) pt
    join public.pagamentos pg2 on pg2.semana_inicio = v_ini
      and (pg2.chave = pt.chave or (pt.vendedor_id is not null and pg2.vendedor_id = pt.vendedor_id)
           or (pt.discord_id is not null and pg2.discord_id = pt.discord_id))
    where m.id = p_id
    order by pg2.pago_em desc limit 1;
    if pg.id is not null then v_nome := pg.vendedor_nome; end if;
  end if;
  if pg.id is not null then
    raise exception 'Não é possível cancelar o registro #%: o pagamento de % da semana de % a % já foi feito em % por %. O valor pago já inclui este bônus.',
      v_numero, v_nome, to_char(v_ini, 'DD/MM'), to_char(v_ini + 6, 'DD/MM/YYYY'),
      to_char(pg.pago_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY "às" HH24:MI'), coalesce(pg.pago_por_nome, 'um administrador');
  end if;

  if p_tipo = 'acao' then
    update public.acoes set cancelada = true, cancelada_em = now(), cancelada_motivo = v_motivo, cancelada_por = public._nome_logado() where id = p_id;
  else
    -- a lavagem do dinheiro sujo sai da fila junto; se já começou, precisa voltar para a fila antes
    select * into v_lav from public.lavagens where meta_p1_id = p_id and status <> 'cancelada' for update;
    if v_lav.status <> 'fila' then
      raise exception 'O dinheiro desta entrada já está %. Na fila de lavagem, volte a lavagem #% para a fila antes de cancelar.',
        case when v_lav.status = 'concluida' then 'lavado' else 'sendo lavado' end, v_lav.numero;
    end if;
    update public.metas_p1 set cancelada = true, cancelada_em = now(), cancelada_motivo = v_motivo, cancelada_por = public._nome_logado() where id = p_id;
    if v_lav.id is not null then
      update public.lavagens set status = 'cancelada', cancelada_em = now(), cancelada_motivo = left('Entrada de P1 cancelada: ' || v_motivo, 300),
        maquinas = null, maquinas_ids = null, atualizado_por = public._nome_logado(), atualizado_em = now(), discord_ok = false where id = v_lav.id;
      perform public._lavagens_discord_tentar();
    end if;
  end if;
end;
$$;

-- Exclui de vez um registro já cancelado: ação ('acao', com o agendamento e os escalados dela), entrada de P1 ('p1') ou
-- itens pegos de P1 ('retirada'). Só o DEV; sem como desfazer.
drop function if exists public.excluir_registro_p1(text, uuid);
create or replace function public.excluir_registro(p_tipo text, p_id uuid)
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_agendamento uuid;
begin
  if not public._e_dev() then raise exception 'Só o DEV pode excluir registros.'; end if;
  if p_tipo = 'acao' then
    delete from public.acoes where id = p_id and cancelada returning id, agendamento_id into v_id, v_agendamento;
    delete from public.acoes_agendadas where id = v_agendamento;
  elsif p_tipo = 'p1' then
    delete from public.metas_p1 where id = p_id and cancelada returning id into v_id;
  elsif p_tipo = 'retirada' then
    delete from public.p1_retiradas where id = p_id and cancelada returning id into v_id;
  else
    raise exception 'Tipo de registro inválido.';
  end if;
  if v_id is null then raise exception 'Registro não encontrado ou não cancelado. Só dá para excluir o que já foi cancelado.'; end if;
end;
$$;
revoke execute on function public.excluir_registro(text, uuid) from public, anon;
grant execute on function public.excluir_registro(text, uuid) to authenticated;

-- Percentuais de bonificação para a página (as configurações só os admins leem).
create or replace function public.registros_config()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object('percentual_acao', coalesce(c.percentual_bonus_acao, 0), 'percentual_p1', coalesce(c.percentual_bonus_p1, 0),
                            'meta_acao', coalesce(c.meta_acao, 0), 'meta_p1', coalesce(c.meta_p1, 0),
                            'limite_itens_p1', coalesce(c.limite_itens_p1, 0), 'taxa_lavagem', public._taxa_lavagem_membro())
  from (select 1) x left join public.configuracoes c on c.id = 1;
$$;

revoke execute on function public._notificar_registro(text, uuid) from public, anon, authenticated;
revoke execute on function public.registrar_meta_p1(numeric, text, jsonb, jsonb, text, text) from public, anon;
revoke execute on function public.cancelar_registro(text, uuid, text) from public, anon;
revoke execute on function public.registros_config() from public, anon;
grant execute on function public.registrar_meta_p1(numeric, text, jsonb, jsonb, text, text) to authenticated;
grant execute on function public.cancelar_registro(text, uuid, text) to authenticated;
grant execute on function public.registros_config() to authenticated;

-- -----------------------------------------------------------------------------
-- Agendamentos
-- -----------------------------------------------------------------------------

-- Relatório semanal: confere a cada 5 minutos se chegou o dia e o horário escolhidos na aba Discord.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-relatorio-semanal';
select cron.schedule('bluedragons-relatorio-semanal', '* * * * *', 'select public._relatorio_automatico()');

-- Nomes do Discord: aplica as respostas anteriores e pede os nomes de novo a cada 10 minutos.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-membros-discord';
select cron.schedule('bluedragons-membros-discord', '*/30 * * * *', 'select public._discord_membros_sincronizar()');
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-nomes-discord';
select cron.schedule('bluedragons-nomes-discord', '*/10 * * * *', 'select public._discord_aplicar_nomes(); select public._discord_buscar_nomes(null);');

-- Fórum de parceiros: confere e atualiza a cada minuto (sem categoria configurada, não faz nada).
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-forum-parceiros';
select cron.schedule('bluedragons-forum-parceiros', '* * * * *', 'select public._forum_sincronizar()');
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-emojis-produtos';
select cron.schedule('bluedragons-emojis-produtos', '* * * * *', 'select public._emojis_sincronizar()');

-- Fila de lavagem no Discord: posta / edita o que ficou pendente a cada minuto.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-lavagens-discord';
select cron.schedule('bluedragons-lavagens-discord', '* * * * *', 'select public._lavagens_discord_sincronizar()');

-- Escalações das ações no Discord: posta / edita o que ficou pendente a cada minuto.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-escalacoes-discord';
select cron.schedule('bluedragons-escalacoes-discord', '* * * * *', 'select public._escalacoes_discord_sincronizar()');

-- Novidades com mais de 90 dias saem da lista.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-limpar-novidades';
select cron.schedule('bluedragons-limpar-novidades', '30 7 * * *', $$delete from public.novidades where criado_em < now() - interval '90 days' or (not publicada and criado_em < now() - interval '1 day')$$);

-- Logs de login com mais de 30 dias saem da lista.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-limpar-logs-login';
select cron.schedule('bluedragons-limpar-logs-login', '40 7 * * *', $$delete from public.login_logs where criado_em < now() - interval '30 days'$$);
