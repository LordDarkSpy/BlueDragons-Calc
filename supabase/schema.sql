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
create or replace function public._calculo_servico(p_bruto numeric, p_taxa_lavagem numeric, p_taxa_secagem numeric, p_taxa_cliente numeric)
returns table (valor_maquina numeric, valor_secagem numeric, valor_organizacao numeric, valor_cliente numeric)
language sql immutable
as $$
  select l.v, s.v, round(p_bruto - l.v - s.v - c.v), c.v
  from (select round(p_bruto * coalesce(p_taxa_lavagem, 0) / 100) as v) l
  cross join lateral (select round((p_bruto - l.v) * coalesce(p_taxa_secagem, 0) / 100) as v) s
  cross join lateral (select round(p_bruto - p_bruto * coalesce(p_taxa_cliente, 0) / 100) as v) c;
$$;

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
  'aprovar_cadastros', 'ver_lavagens', 'agendar_lavagem', 'gerenciar_lavagens', 'agendar_mochila', 'gerenciar_mochilas'] $$;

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
     and (to_jsonb(new) - array['permissoes', 'cargos_admin', 'nome_organizacao', 'moeda', 'percentual_comissao', 'relatorio_automatico', 'relatorio_dia', 'relatorio_hora', 'lavagem_maquinas', 'lavagem_max_maquina', 'fabricacao_impressoras', 'fabricacao_max_impressora', 'fabricacao_segundos', 'fabricacao_produto_id', 'atualizado_em'])
       is distinct from (to_jsonb(old) - array['permissoes', 'cargos_admin', 'nome_organizacao', 'moeda', 'percentual_comissao', 'relatorio_automatico', 'relatorio_dia', 'relatorio_hora', 'lavagem_maquinas', 'lavagem_max_maquina', 'fabricacao_impressoras', 'fabricacao_max_impressora', 'fabricacao_segundos', 'fabricacao_produto_id', 'atualizado_em']) then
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
       or new.fabricacao_produto_id is distinct from old.fabricacao_produto_id)
     and not public._e_lider() then
    raise exception 'Só o líder pode alterar a gestão de acessos e permissões.';
  end if;

  -- Troca de servidor: recomeça do zero. Apaga as vendas (ranking e relatórios saem delas), os pagamentos,
  -- as notificações (🔔), os webhooks e tudo do Discord antigo. Ficam produtos, parcerias, usuários e perfis.
  if new.discord_servidor_id is distinct from old.discord_servidor_id then
    truncate public.venda_itens, public.vendas, public.pagamentos, public.novidades restart identity;
    new.webhook_vendas := null;
    new.webhook_relatorios := null;
    new.webhook_pagamentos := null;
    new.webhook_prints := null;
    new.webhook_lavagens := null;
    delete from public.discord_cargos where true;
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

-- Semana a marcar como "já enviada" para um dia/horário: a atual se o horário desta semana já passou.
create or replace function public._semana_do_relatorio(p_dia int, p_hora time)
returns date
language sql stable
as $$
  select case when (public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date) + (p_dia - 1)) + p_hora
                   <= (now() at time zone 'America/Sao_Paulo')
              then public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date) end;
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
begin
  select * into c from public.configuracoes where id = 1;
  if not c.notificar_vendas or coalesce(c.webhook_vendas, '') = '' then
    return;
  end if;

  select * into v from public.vendas where id = p_venda_id;
  select discord_id into v_discord from public.vendedores where id = v.vendedor_id;

  select string_agg(coalesce('<:' || e.nome || ':' || e.emoji_id || '> ', i.icone || ' ', '')
                    || case when i.valor_bruto is not null
                         then '**' || i.quantidade || 'x ' || i.produto_nome || '** — bruto ' || public._formatar_valor(i.valor_bruto)
                              || case when i.valor_secagem is not null
                                   then ' · lavagem ' || public._formatar_valor(i.valor_maquina) || ' · secagem ' || public._formatar_valor(i.valor_secagem)
                                   else '' end
                              || E'\n　🏦 Depositar no painel: **' || public._formatar_valor(i.subtotal) || '**'
                              || ' · 💵 Devolver ao cliente: **' || public._formatar_valor(i.valor_cliente) || '**'
                         else '**' || i.quantidade || 'x ' || i.produto_nome || '** — ' || public._formatar_valor(i.subtotal) end,
                    E'\n' order by i.id)
    into v_itens
    from public.venda_itens i left join public.discord_emojis e on e.produto_id = i.produto_id
    where i.venda_id = v.id;


  v_campos := jsonb_build_array(
    jsonb_build_object('name', '👤 Vendedor', 'value', v.vendedor_nome, 'inline', true),
    jsonb_build_object('name', '🏷️ Tipo de venda', 'value',
      case when v.com_parceria then '🤝 Parceria' else '🛣️ Pista' end, 'inline', true)
  );
  if coalesce(v.cliente, v.parceria_nome, '') <> '' then
    v_campos := v_campos || jsonb_build_object('name', case when v.com_parceria then '🤝 Cliente (parceiro)' else '🧍 Cliente' end,
      'value', coalesce(v.cliente, v.parceria_nome), 'inline', true);
  end if;
  v_campos := v_campos || jsonb_build_array(
    jsonb_build_object('name', 'Total', 'value', '**' || public._formatar_valor(v.total) || '**', 'inline', true),
    jsonb_build_object('name', 'Comissão', 'value', public._formatar_valor(v.comissao), 'inline', true)
  );
  if coalesce(v.observacao, '') <> '' then
    v_campos := v_campos || jsonb_build_object('name', 'Observação', 'value', left(v.observacao, 1024));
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

  -- Serviço: quantidade × preço bruto (pista ou parceria); a conta (máquina, organização, cliente) é feita sobre o bruto total.
  select coalesce(jsonb_agg(x), '[]'::jsonb),
         coalesce(sum(x.subtotal), 0),
         coalesce(sum(x.comissao), 0)
    into v_linhas, v_total, v_comissao
  from (
    select q.produto_id, p.nome, p.icone, q.quantidade,
           case when p.servico then round(s.valor_organizacao / q.quantidade, 2)
                when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end as preco,
           case when p.servico then s.valor_organizacao
                else q.quantidade * (case when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end) end as subtotal,
           -- comissão: sobre o preço de parceria (ou o de pista, se o produto não tem preço de parceria)
           round(case when p.servico then s.valor_organizacao
                      else q.quantidade * (case when p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end) end * v_pct, 2) as comissao,
           p.craft as craft_un,
           case when p.servico then q.quantidade * (case when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end) end as valor_bruto,
           p.taxa_maquina, p.taxa_secagem,
           case when p.servico then (case when v_com and p.permite_parceria then p.taxa_parceria else p.taxa_pista end) end as taxa_cliente,
           s.valor_maquina, s.valor_secagem, s.valor_cliente
    from (select i.produto_id, sum(i.quantidade)::int as quantidade
          from jsonb_to_recordset(p_itens) as i (produto_id uuid, quantidade bigint)
          where i.quantidade > 0 group by i.produto_id) q
    join public.produtos p on p.id = q.produto_id and p.ativo
    left join lateral public._calculo_servico(q.quantidade * (case when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end),
                                              p.taxa_maquina, p.taxa_secagem,
                                              case when v_com and p.permite_parceria then p.taxa_parceria else p.taxa_pista end) s on p.servico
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

  insert into public.vendas (vendedor_id, vendedor_nome, parceria_id, parceria_nome, com_parceria, cliente, total, comissao, observacao)
  -- Na parceria, o cliente é o próprio parceiro; na pista, o cliente é opcional.
  values (v_vendedor.id, coalesce(v_vendedor.nome_discord, v_vendedor.nome), v_parceria.id, v_parceria.nome, v_com,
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
      left join lateral (select sum(i.quantidade) as qtd from public.venda_itens i where i.venda_id = ve.id) it on true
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

  insert into public.vendas (vendedor_id, vendedor_nome, parceria_id, parceria_nome, com_parceria, cliente, total, comissao, observacao, refeita_de_numero)
  values (v.vendedor_id, v.vendedor_nome, v.parceria_id, coalesce(v_parceria.nome, v.parceria_nome), v.com_parceria,
          case when v.com_parceria then v_parceria.nome else v.cliente end, 0, 0,
          left(concat_ws(' · ', 'Refeita da venda #' || v.numero || ' por ' || public._nome_logado() || ' (preços atuais)', v.observacao), 300), v.numero)
  returning id, numero into v_id, v_numero;

  insert into public.venda_itens (venda_id, produto_id, produto_nome, icone, quantidade, preco_unitario, subtotal, comissao, craft,
                                  valor_bruto, taxa_maquina, taxa_secagem, taxa_cliente, valor_maquina, valor_secagem, valor_cliente)
  select v_id, p.id, p.nome, p.icone, i.quantidade, x.preco, case when p.servico then s.valor_organizacao else i.quantidade * x.preco end,
         case when p.servico then round(s.valor_organizacao * v_pct, 2)
              else round(i.quantidade * (case when p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end) * v_pct, 2) end,
         public._craft_total(p.craft, i.quantidade),
         case when p.servico then i.quantidade * (case when v.com_parceria and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end) end,
         p.taxa_maquina, p.taxa_secagem,
         case when p.servico then (case when v.com_parceria and p.permite_parceria then p.taxa_parceria else p.taxa_pista end) end,
         s.valor_maquina, s.valor_secagem, s.valor_cliente
  from public.venda_itens i
  join public.produtos p on p.id = i.produto_id
  left join lateral public._calculo_servico(i.quantidade * (case when v.com_parceria and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end),
                                            p.taxa_maquina, p.taxa_secagem,
                                            case when v.com_parceria and p.permite_parceria then p.taxa_parceria else p.taxa_pista end) s on p.servico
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
    'por_vendedor', coalesce((
      select jsonb_agg(x order by x.total desc) from (
        select s.*, coalesce(pg.pago, 0) as pago, greatest(s.comissao - coalesce(pg.pago, 0), 0) as pendente,
               pg.pago_em, pg.pago_por
        from (
          select v.vendedor_id, coalesce(max(vd.nome_discord), max(vd.nome), max(v.vendedor_nome)) as nome,
                 max(vd.avatar) as avatar, max(vd.id_pagamento) as id_pagamento, max(vd.discord_id) as discord_id,
                 count(*) as quantidade, sum(v.total) as total, sum(v.comissao) as comissao
          from v left join public.vendedores vd on vd.id = v.vendedor_id
          group by v.vendedor_id
        ) s
        left join lateral (
          select sum(p.valor) as pago, max(p.pago_em) as pago_em,
                 (array_agg(p.pago_por_nome order by p.pago_em desc))[1] as pago_por
          from public.pagamentos p
          where p.vendedor_id = s.vendedor_id and p.semana_inicio = public._inicio_semana(p_inicio)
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
        select ic.material as nome, sum(ic.quantidade) as quantidade from ic group by ic.material having sum(ic.quantidade) > 0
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

-- Monta a mensagem do relatório: um único embed, com tabelas no estilo da planilha.
-- r: resultado de _relatorio (+ total_anterior, opcional).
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
  v_moeda text := btrim((select moeda from public.configuracoes where id = 1));
  v_itens numeric;
  v_txt text;
  v_var text := '';
  v_tab text := '';
  v_linhas text;
  v_prev text;
  v_embeds jsonb;
begin
  select * into c from public.configuracoes where id = 1;
  select coalesce(sum((e->>'quantidade')::numeric), 0) into v_itens from jsonb_array_elements(coalesce(r->'por_produto', '[]')) e;
  if v_anterior is not null and v_anterior > 0 then
    v_var := ' · ' || case when v_total >= v_anterior then '📈 +' else '📉 ' end
             || round((v_total - v_anterior) / v_anterior * 100) || '% vs. semana anterior';
  end if;

  -- RESUMO (todas as tabelas têm no máximo 37 caracteres por linha, para não quebrar no Discord)
  v_tab := 'RESUMO' || E'\n'
    || public._col('Total vendido', 23) || public._col(public._num(v_total), 14, true) || E'\n'
    || public._col('Vendas', 23) || public._col(v_qtd::text, 14, true) || E'\n'
    || public._col('Itens vendidos', 23) || public._col(public._num(v_itens), 14, true) || E'\n'
    || public._col('Com parceria', 23) || public._col(public._num((r->>'total_com_parceria')::numeric), 14, true) || E'\n'
    || public._col('Pista', 23) || public._col(public._num((r->>'total_sem_parceria')::numeric), 14, true) || E'\n'
    || public._col('Comissões (' || v_pct || '%)', 23) || public._col(public._num((r->>'comissao')::numeric), 14, true);

  -- LAVAGEM DE DINHEIRO (só quando houve lavagem vendida na semana)
  if coalesce((r->'lavagens'->>'quantidade')::int, 0) > 0 then
    v_tab := v_tab || E'\n\n' || 'LAVAGEM DE DINHEIRO' || E'\n' || repeat('-', 37) || E'\n'
      || public._col('Valor lavado (bruto)', 23) || public._col(public._num((r->'lavagens'->>'bruto')::numeric), 14, true) || E'\n'
      || public._col('Pago a clientes', 23) || public._col(public._num((r->'lavagens'->>'cliente')::numeric), 14, true) || E'\n'
      || public._col('Depositado no painel', 23) || public._col(public._num((r->'lavagens'->>'painel')::numeric), 14, true) || E'\n'
      || public._col('Comissão paga', 23) || public._col(public._num((r->'lavagens'->>'comissao')::numeric), 14, true);
  end if;

  if jsonb_array_length(coalesce(r->'por_vendedor', '[]')) > 0 then
    -- VENDEDORES: 13 + 5 + 10 + 9 = 37
    select string_agg(public._col(ord || '.' || (e->>'nome'), 13) || public._col(e->>'quantidade', 5, true)
                      || public._col(public._num((e->>'total')::numeric), 10, true)
                      || public._col(public._num((e->>'comissao')::numeric), 9, true),
                      E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(r->'por_vendedor') with ordinality t (e, ord) where ord <= 12;
    v_tab := v_tab || E'\n\n'
      || public._col('VENDEDOR', 13) || public._col('VEND', 5, true) || public._col('TOTAL', 10, true) || public._col('COMISSÃO', 9, true) || E'\n'
      || repeat('-', 37) || E'\n' || v_linhas || E'\n' || repeat('-', 37) || E'\n'
      || public._col('TOTAL', 13) || public._col(v_qtd::text, 5, true) || public._col(public._num(v_total), 10, true)
      || public._col(public._num((r->>'comissao')::numeric), 9, true);

    -- PAGAMENTO (quem tem comissão, com o ID para pagamento): 13 + 1 + 12 + 11 = 37 (espaço entre o nome e o ID)
    select string_agg(public._col(e->>'nome', 13) || ' ' || public._col(coalesce(nullif(e->>'id_pagamento', ''), '-'), 12)
                      || public._col(case when (e->>'pendente')::numeric <= 0 then 'PAGO' else public._num((e->>'pendente')::numeric) end, 11, true),
                      E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(r->'por_vendedor') with ordinality t (e, ord)
      where (e->>'comissao')::numeric > 0 and ord <= 12;
    if v_linhas is not null then
      v_tab := v_tab || E'\n\n'
        || public._col('PAGAMENTO', 13) || ' ' || public._col('ID PGTO', 12) || public._col('A PAGAR', 11, true) || E'\n'
        || repeat('-', 37) || E'\n' || v_linhas;
    end if;

    -- PARCERIAS: 20 + 5 + 12 = 37
    select string_agg(public._col(e->>'nome', 20) || public._col(e->>'quantidade', 5, true)
                      || public._col(public._num((e->>'total')::numeric), 12, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(r->'por_parceria') with ordinality t (e, ord) where ord <= 8;
    if v_linhas is not null then
      v_tab := v_tab || E'\n\n'
        || public._col('CLIENTE/PARCERIA', 20) || public._col('VEND', 5, true) || public._col('TOTAL', 12, true) || E'\n'
        || repeat('-', 37) || E'\n' || v_linhas;
    end if;

    -- PRODUTOS: 20 + 5 + 12 = 37
    select string_agg(public._col(e->>'nome', 20) || public._col(public._num((e->>'quantidade')::numeric), 5, true)
                      || public._col(public._num((e->>'total')::numeric), 12, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(r->'por_produto') with ordinality t (e, ord) where ord <= 10;
    if v_linhas is not null then
      v_tab := v_tab || E'\n\n'
        || public._col('PRODUTO', 20) || public._col('QTD', 5, true) || public._col('TOTAL', 12, true) || E'\n'
        || repeat('-', 37) || E'\n' || v_linhas;
    end if;

    -- CRAFT: 25 + 12 = 37
    select string_agg(public._col(e->>'nome', 25) || public._col(public._qtd((e->>'quantidade')::numeric), 12, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(coalesce(r->'craft', '[]')) with ordinality t (e, ord) where ord <= 15;
    if v_linhas is not null then
      v_tab := v_tab || E'\n\n'
        || public._col('CRAFT USADO', 25) || public._col('QTD', 12, true) || E'\n'
        || repeat('-', 37) || E'\n' || v_linhas;
    end if;
  else
    v_tab := v_tab || E'\n\n' || 'Nenhuma venda registrada nesta semana.';
  end if;

  v_txt := '**Semana de ' || to_char(v_ini, 'DD/MM') || ' a ' || to_char(v_fim, 'DD/MM/YYYY') || '**' || v_var
           || E'\n' || 'Valores em ' || coalesce(nullif(v_moeda, ''), 'R$') || E'\n'
           || '```' || E'\n' || left(v_tab, 3600) || E'\n' || '```';

  v_embeds := jsonb_build_array(jsonb_build_object(
      'author', jsonb_build_object('name', c.nome_organizacao, 'icon_url', v_logo),
      'title', '📊 Relatório semanal' || case when p_simulado then ' (simulação)' else '' end,
      'description', v_txt,
      'color', 2001125));

  -- PREVISÃO DA PRÓXIMA SEMANA (segundo embed): vendas esperadas e materiais de craft
  if jsonb_array_length(coalesce(r->'previsao'->'produtos', '[]')) > 0 then
    v_prev := '';
    select string_agg(public._col('Valor lavado', 23) || public._col(public._num((e->>'bruto')::numeric), 14, true), E'\n')
      into v_linhas
      from jsonb_array_elements(r->'previsao'->'produtos') e where (e->>'servico')::boolean;
    if v_linhas is not null then
      v_prev := 'LAVAGEM DE DINHEIRO' || E'\n' || repeat('-', 37) || E'\n' || v_linhas || E'\n\n';
    end if;
    select string_agg(public._col(e->>'nome', 20) || public._col(public._num((e->>'quantidade')::numeric), 5, true)
                      || public._col(public._num((e->>'total')::numeric), 12, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(r->'previsao'->'produtos') with ordinality t (e, ord)
      where not (e->>'servico')::boolean and ord <= 15;
    if v_linhas is not null then
      v_prev := v_prev || public._col('PRODUTO', 20) || public._col('QTD', 5, true) || public._col('TOTAL', 12, true) || E'\n'
        || repeat('-', 37) || E'\n' || v_linhas || E'\n\n';
    end if;
    select string_agg(public._col(e->>'nome', 25) || public._col(public._qtd((e->>'quantidade')::numeric), 12, true), E'\n' order by ord)
      into v_linhas
      from jsonb_array_elements(coalesce(r->'previsao'->'craft', '[]')) with ordinality t (e, ord) where ord <= 15;
    if v_linhas is not null then
      v_prev := v_prev || public._col('CRAFT PREVISTO', 25) || public._col('QTD', 12, true) || E'\n'
        || repeat('-', 37) || E'\n' || v_linhas;
    end if;
    v_embeds := v_embeds || jsonb_build_array(jsonb_build_object(
      'title', '🔮 Previsão da próxima semana',
      'description', '**' || to_char((r->'previsao'->>'inicio')::date, 'DD/MM') || ' a '
        || to_char((r->'previsao'->>'fim')::date, 'DD/MM/YYYY') || '** · média das últimas '
        || (r->'previsao'->>'semanas') || ' semana' || case when (r->'previsao'->>'semanas')::int = 1 then '' else 's' end
        || ' (as mais recentes pesam mais)' || E'\n'
        || '```' || E'\n' || left(rtrim(v_prev, E'\n'), 1700) || E'\n' || '```',
      'color', 10181046));
  end if;
  -- rodapé e horário no último embed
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
    jsonb_build_object('nome', 'Vendedor Exemplo 4', 'quantidade', 3, 'total', v_total - round(v_total * 0.38) - round(v_total * 0.27) - round(v_total * 0.2), 'comissao', round((v_total * 0.15) * v_pct * 0.9), 'pago', 0, 'pendente', round((v_total * 0.15) * v_pct * 0.9)));

  r := jsonb_build_object(
    'inicio', v_ini, 'fim', v_ini + 6,
    'quantidade', 24, 'total', v_total, 'total_anterior', round(v_total * 0.86),
    'total_com_parceria', round(v_total * 0.62), 'total_sem_parceria', v_total - round(v_total * 0.62),
    'comissao', round(v_total * v_pct * 0.9), 'percentual_comissao', v_pct,
    'por_vendedor', v_vend,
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

-- Usado pelo agendamento (a cada 5 minutos): envia o relatório da semana anterior
-- no dia e horário escolhidos (horário de Brasília), uma vez por semana.
create or replace function public._relatorio_automatico()
returns void
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  v_agora timestamp := now() at time zone 'America/Sao_Paulo';
  v_semana date := public._inicio_semana((now() at time zone 'America/Sao_Paulo')::date);
begin
  select * into c from public.configuracoes where id = 1;
  if not c.relatorio_automatico then return; end if;
  if extract(isodow from v_agora) <> c.relatorio_dia or v_agora::time < c.relatorio_hora then return; end if;
  if c.relatorio_ultima_semana is not distinct from v_semana then return; end if;
  update public.configuracoes set relatorio_ultima_semana = v_semana where id = 1;
  perform public._enviar_relatorio(v_semana - 7);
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

-- Registra o pagamento da comissão de um vendedor numa semana e avisa no Discord.
-- O valor é calculado aqui (o que ainda falta pagar), nunca vem do navegador.
create or replace function public.registrar_pagamento(p_vendedor_id uuid, p_semana_inicio date, p_observacao text default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  c public.configuracoes;
  vd public.vendedores;
  eu public.vendedores;
  v_ini date := public._inicio_semana(p_semana_inicio);
  v_comissao numeric;
  v_pago numeric;
  v_valor numeric;
  v_obs text := nullif(btrim(coalesce(p_observacao, '')), '');
  v_nome text;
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
  if length(v_obs) > 300 then
    raise exception 'A observação pode ter no máximo 300 caracteres.';
  end if;
  select * into vd from public.vendedores where id = p_vendedor_id;
  if vd.id is null then
    raise exception 'Vendedor não encontrado.';
  end if;

  -- Evita pagamento em dobro com dois cliques (ou dois admins) ao mesmo tempo.
  perform pg_advisory_xact_lock(hashtext('pagamento:' || p_vendedor_id::text || ':' || v_ini::text));

  select coalesce(sum(ve.comissao), 0) into v_comissao
  from public.vendas ve
  where ve.vendedor_id = p_vendedor_id and not ve.cancelada
    and ve.criado_em >= (v_ini::timestamp at time zone 'America/Sao_Paulo')
    and ve.criado_em < ((v_ini + 7)::timestamp at time zone 'America/Sao_Paulo');
  select coalesce(sum(valor), 0) into v_pago
  from public.pagamentos where vendedor_id = p_vendedor_id and semana_inicio = v_ini;

  v_valor := v_comissao - v_pago;
  if v_valor <= 0 then
    raise exception 'Não há valor pendente para este vendedor nesta semana.';
  end if;

  eu := public._vendedor_atual();
  v_nome := coalesce(vd.nome_discord, vd.nome);
  v_quem := coalesce(eu.nome_discord, eu.nome, 'Administrador');

  insert into public.pagamentos (vendedor_id, vendedor_nome, semana_inicio, valor, observacao, pago_por_discord, pago_por_nome)
  values (vd.id, v_nome, v_ini, v_valor, v_obs, public._discord_id(), v_quem)
  returning id into v_id;

  -- Notificação (🔔) só para quem recebeu.
  insert into public.novidades (tipo, titulo, descricao, publicada, autor_uid, autor, para_vendedor)
  values ('pagamento', 'Pagamento recebido: ' || public._formatar_valor(v_valor),
    concat_ws(' · ', 'Comissão da semana ' || to_char(v_ini, 'DD/MM') || ' a ' || to_char(v_ini + 6, 'DD/MM/YYYY'),
      'Pago por ' || v_quem, v_obs),
    true, auth.uid(), v_quem, vd.id);

  -- Aviso no Discord (falha no envio não desfaz o pagamento).
  begin
    select * into c from public.configuracoes where id = 1;
    v_url := coalesce(nullif(c.webhook_pagamentos, ''), nullif(c.webhook_relatorios, ''), nullif(c.webhook_vendas, ''));
    if v_url is not null then
      v_campos := jsonb_build_array(
        jsonb_build_object('name', '👤 Vendedor', 'value',
          case when coalesce(vd.discord_id, '') <> '' then '<@' || vd.discord_id || '>' || E'\n' || v_nome else v_nome end, 'inline', true),
        jsonb_build_object('name', '🗓️ Semana', 'value', to_char(v_ini, 'DD/MM') || ' a ' || to_char(v_ini + 6, 'DD/MM/YYYY'), 'inline', true),
        jsonb_build_object('name', '💰 Valor pago', 'value', '**' || public._formatar_valor(v_valor) || '**', 'inline', true),
        jsonb_build_object('name', '🆔 ID para pagamento', 'value', coalesce('`' || nullif(vd.id_pagamento, '') || '`', '—'), 'inline', true),
        jsonb_build_object('name', '✍️ Pago por', 'value', v_quem, 'inline', true)
      );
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
        'content', case when coalesce(vd.discord_id, '') <> ''
          then '💸 <@' || vd.discord_id || '>, sua comissão foi paga!' end,
        'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb, 'users',
          case when coalesce(vd.discord_id, '') <> '' then jsonb_build_array(vd.discord_id) else '[]'::jsonb end),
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
grant execute on function public.registrar_pagamento(uuid, date, text) to authenticated;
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
as $$ select array['vendas', 'pagamentos', 'parcerias', 'novidades', 'logs_login', 'solicitacoes', 'lavagens', 'mochilas']; $$;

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
  if to_regprocedure('public._calculo_servico(numeric, numeric, numeric, numeric)') is not null then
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

-- Máquinas e máximo por máquina, para as páginas (as configurações só os admins leem).
create or replace function public.lavagem_config()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object('maquinas', coalesce(c.lavagem_maquinas, 1), 'maximo', c.lavagem_max_maquina)
  from (select 1) x left join public.configuracoes c on c.id = 1;
$$;
revoke execute on function public.lavagem_config() from public, anon;
grant execute on function public.lavagem_config() to authenticated;

-- Lotes de uma lavagem: valor ÷ máximo por máquina (sem máximo, 1).
create or replace function public._lavagem_lotes(p_valor numeric)
returns int
language sql stable
set search_path = public
as $$
  select greatest(1, coalesce(ceil(p_valor / nullif((select lavagem_max_maquina from public.configuracoes where id = 1), 0))::int, 1));
$$;

-- Duração (min) de uma lavagem: o tempo total (numa máquina) dividido em lotes iguais, rodando em p_maquinas ao mesmo tempo.
create or replace function public._lavagem_duracao(p_minutos numeric, p_lotes int, p_maquinas int)
returns numeric
language sql immutable
as $$
  select coalesce(p_minutos, 0) / greatest(coalesce(p_lotes, 1), 1)
         * ceil(greatest(coalesce(p_lotes, 1), 1)::numeric / greatest(least(coalesce(p_maquinas, 1), greatest(coalesce(p_lotes, 1), 1)), 1));
$$;

-- Máquinas livres agora (cada lavagem em andamento ocupa as suas).
create or replace function public._lavagem_maquinas_livres(p_exceto uuid default null)
returns int
language sql stable
set search_path = public
as $$
  select coalesce((select lavagem_maquinas from public.configuracoes where id = 1), 1)
       - coalesce((select sum(coalesce(maquinas, 1)) from public.lavagens
                   where status in ('lavando', 'secando') and id is distinct from p_exceto), 0)::int;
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
create or replace function public._lavagem_discord_corpo(l public.lavagens, p_posicao int, p_inicio timestamptz, p_fim timestamptz)
returns jsonb
language plpgsql stable
set search_path = public
as $$
declare
  v_etapa text;
  v_cor int;
  v_situacao text;
  v_tempo text;
  v_conta text;
  v_w int;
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
  -- Duração com as máquinas (as que ocupa, se já começou; senão uma por lote, até o total) e os lotes.
  v_lotes := coalesce(l.lotes, public._lavagem_lotes(l.valor));
  v_maq := case when l.status in ('lavando', 'secando') then coalesce(l.maquinas, 1)
                else least(v_lotes, coalesce((select lavagem_maquinas from public.configuracoes where id = 1), 1)) end;
  v_dur := public._lavagem_duracao(l.minutos, v_lotes, v_maq);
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
      || coalesce(E'\n🧾 Venda #' || l.venda_numero, E'\n🧾 Venda ainda não registrada')
    else '✖ **Cancelada** <t:' || extract(epoch from l.cancelada_em)::bigint || ':f>' || coalesce(E'\n📝 ' || l.cancelada_motivo, '') end;

  -- Conta alinhada (bloco de código: colunas certas no Discord).
  pct := case when l.taxa_cliente is null then '' else ' (' || replace(trim_scale(100 - l.taxa_cliente)::text, '.', ',') || '%)' end;
  v_w := greatest(length(public._formatar_valor(l.valor)), length(public._formatar_valor(l.valor_lavagem)),
                  length(public._formatar_valor(l.valor_secagem)), length(public._formatar_valor(l.valor_cliente)),
                  length(public._formatar_valor(l.valor_organizacao)));
  v_conta := '```' || E'\n'
    || rpad('Valor a lavar', 18) || lpad(public._formatar_valor(l.valor), v_w) || E'\n'
    || rpad('− Lavagem (' || replace(trim_scale(coalesce(l.taxa_lavagem, 0))::text, '.', ',') || '%)', 18) || lpad(public._formatar_valor(l.valor_lavagem), v_w) || E'\n'
    || case when coalesce(l.valor_secagem, 0) > 0
         then rpad('− Secagem (' || replace(trim_scale(coalesce(l.taxa_secagem, 0))::text, '.', ',') || '%)', 18) || lpad(public._formatar_valor(l.valor_secagem), v_w) || E'\n'
         else '' end
    || rpad('− Cliente' || pct, 18) || lpad(public._formatar_valor(l.valor_cliente), v_w) || E'\n'
    || rpad('', 18 + v_w, '─') || E'\n'
    || rpad('= Painel', 18) || lpad(public._formatar_valor(l.valor_organizacao), v_w) || E'\n'
    || '```';

  ts := to_char(l.criado_em at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"');
  return jsonb_build_object(
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb),
    'embeds', jsonb_build_array(jsonb_build_object(
      'title', left('Lavagem #' || l.numero || '  ·  ' || v_etapa, 256),
      'color', v_cor,
      'description', left(
        '👤 **' || l.nome || '**' || E'\n'
        || '🆔 `' || l.id_cliente || '`' || coalesce('  ·  📞 `' || l.contato || '`', '') || E'\n'
        || case when l.com_parceria then '🤝 Parceria' || coalesce(' — ' || l.parceria_nome, '') else '🛣️ Pista' end
        || E'\n\n' || v_situacao, 4000),
      'fields', jsonb_build_array(
        jsonb_build_object('name', '💵 Devolver ao cliente', 'value', '**' || public._formatar_valor(l.valor_cliente) || '**', 'inline', true),
        jsonb_build_object('name', '🏦 Depositar no painel', 'value', '**' || public._formatar_valor(l.valor_organizacao) || '**', 'inline', true),
        jsonb_build_object('name', '⏱ Tempo', 'value', v_tempo, 'inline', true))
        || case when jsonb_array_length(coalesce(l.materiais, '[]')) > 0
             then jsonb_build_array(jsonb_build_object('name', '🧰 Materiais', 'value', left((select string_agg('**' || public._qtd((m->>'quantidade')::numeric) || '** ' || (m->>'material'), ' · ')
                                                                                      from jsonb_array_elements(l.materiais) m), 1024), 'inline', true))
             when l.alvejante > 0 then jsonb_build_array(jsonb_build_object('name', '🧴 ' || coalesce(l.alvejante_nome, 'Alvejante'), 'value', '**' || l.alvejante || '**', 'inline', true))
             else '[]'::jsonb end
        || jsonb_build_array(
        jsonb_build_object('name', '🧮 Conta', 'value', left(v_conta, 1024)))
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
  v_m int := greatest(coalesce((select lavagem_maquinas from public.configuracoes where id = 1), 1), 1);
  v_k int;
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
  -- Quando cada máquina fica livre (agora, ou no fim das lavagens em andamento).
  v_livre := array_fill(now(), array[v_m]);
  for r in select * from public.lavagens where status in ('lavando', 'secando') order by iniciada_em loop
    v_fim := greatest(now(), r.iniciada_em + public._lavagem_duracao(r.minutos, r.lotes, r.maquinas) * interval '1 minute');
    v_k := coalesce(r.maquinas, 1);
    for v_i in 1..v_m loop
      exit when v_k = 0;
      if v_livre[v_i] = now() then v_livre[v_i] := v_fim; v_k := v_k - 1; end if;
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
    if r.status = 'fila' then
      v_pos := v_pos + 1;
      if r.minutos > 0 then
        -- Começa quando a primeira máquina fica livre; usa as livres nesse momento (uma por lote).
        select min(x) into v_ini from unnest(v_livre) x;
        v_k := least(coalesce(r.lotes, public._lavagem_lotes(r.valor)), (select count(*) from unnest(v_livre) x where x <= v_ini)::int);
        v_fim := v_ini + public._lavagem_duracao(r.minutos, coalesce(r.lotes, public._lavagem_lotes(r.valor)), v_k) * interval '1 minute';
        for v_i in 1..v_m loop
          exit when v_k = 0;
          if v_livre[v_i] <= v_ini then v_livre[v_i] := v_fim; v_k := v_k - 1; end if;
        end loop;
      end if;
    elsif r.status in ('lavando', 'secando') and r.minutos > 0 then
      v_fim := r.iniciada_em + public._lavagem_duracao(r.minutos, r.lotes, r.maquinas) * interval '1 minute';
    end if;

    -- Encerrada que nunca foi postada (antes de configurar o canal): não posta o histórico.
    if r.status in ('concluida', 'cancelada') and r.discord_msg_id is null then
      update public.lavagens set discord_ok = true where id = r.id;
      continue;
    end if;

    v_corpo := public._lavagem_discord_corpo(r, v_pos, v_ini, v_fim);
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
-- p_venda_id: venda da calculadora que originou a lavagem (opcional).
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
  p_venda_id uuid default null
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
  v_preco numeric;
  v_valor numeric := round(coalesce(p_valor, 0), 2);
  v_nome text := left(regexp_replace(btrim(coalesce(p_nome, '')), '\s+', ' ', 'g'), 60);
  v_contato text := nullif(left(regexp_replace(btrim(coalesce(p_contato, '')), '\s+', ' ', 'g'), 60), ''); -- opcional
  v_id_cliente text := left(regexp_replace(btrim(coalesce(p_id_cliente, '')), '\s+', ' ', 'g'), 30);
  v_com boolean := coalesce(p_com_parceria, false);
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
  end if;

  select * into p from public.produtos where id = p_produto_id and servico;
  if p.id is null or (not p.ativo and p.id is distinct from l.produto_id) then raise exception 'Escolha o serviço de lavagem.'; end if;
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

  v_taxa := case when v_com and p.permite_parceria then p.taxa_parceria else p.taxa_pista end;
  -- preço bruto por unidade (unidades = valor ÷ preço, como na venda): base do craft
  v_preco := case when v_com and p.permite_parceria then p.preco_com_parceria else p.preco_sem_parceria end;
  select * into s from public._calculo_servico(v_valor, p.taxa_maquina, p.taxa_secagem, v_taxa);

  if p_id is null then
    insert into public.lavagens (produto_id, produto_nome, nome, contato, id_cliente, valor, com_parceria, parceria_id, parceria_nome,
                                 observacao, taxa_lavagem, taxa_secagem, taxa_cliente, valor_lavagem, valor_secagem,
                                 valor_organizacao, valor_cliente, minutos, lotes, materiais, posicao, venda_id, venda_numero, criado_por_id, criado_por_nome)
    values (p.id, p.nome, v_nome, v_contato, v_id_cliente, v_valor, v_com, v_parceria.id, v_parceria.nome,
            nullif(left(btrim(coalesce(p_observacao, '')), 300), ''), p.taxa_maquina, p.taxa_secagem, v_taxa,
            s.valor_maquina, s.valor_secagem, s.valor_organizacao, s.valor_cliente,
            case when p.minutos_por_10mil > 0 then round(v_valor / 10000 * p.minutos_por_10mil, 2) end,
            public._lavagem_lotes(v_valor), public._craft_total(p.craft, round(v_valor / nullif(v_preco, 0))),
            coalesce((select max(posicao) from public.lavagens), 0) + 1, v_venda.id, v_venda.numero,
            v_vendedor.id, coalesce(v_vendedor.nome_discord, v_vendedor.nome))
    returning * into l;
  else
    update public.lavagens set
      produto_id = p.id, produto_nome = p.nome, nome = v_nome, contato = v_contato, id_cliente = v_id_cliente, valor = v_valor,
      com_parceria = v_com, parceria_id = v_parceria.id, parceria_nome = v_parceria.nome,
      observacao = nullif(left(btrim(coalesce(p_observacao, '')), 300), ''),
      taxa_lavagem = p.taxa_maquina, taxa_secagem = p.taxa_secagem, taxa_cliente = v_taxa,
      valor_lavagem = s.valor_maquina, valor_secagem = s.valor_secagem, valor_organizacao = s.valor_organizacao,
      valor_cliente = s.valor_cliente,
      minutos = case when p.minutos_por_10mil > 0 then round(v_valor / 10000 * p.minutos_por_10mil, 2) end,
      lotes = public._lavagem_lotes(v_valor), materiais = public._craft_total(p.craft, round(v_valor / nullif(v_preco, 0))),
      alvejante = null, alvejante_nome = null,
      atualizado_por = public._nome_logado(), atualizado_em = now(), discord_ok = false
    where id = p_id
    returning * into l;
  end if;
  perform public._lavagens_discord_tentar();

  return jsonb_build_object('id', l.id, 'numero', l.numero,
    'na_frente', (select count(*) from public.lavagens x where x.status in ('fila', 'lavando') and x.id <> l.id
                    and (x.status = 'lavando' or x.posicao < l.posicao)));
end;
$$;

-- Etapas e ordem da fila (permissão gerenciar_lavagens):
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
  v_livres int;
  v_motivo text := left(btrim(coalesce(p_motivo, '')), 300);
begin
  perform public._exigir_vendedor();
  if not public.tem_permissao('gerenciar_lavagens') then raise exception 'Seu perfil não gerencia a fila de lavagem.'; end if;
  select * into l from public.lavagens where id = p_id for update;
  if l.id is null then raise exception 'Lavagem não encontrada.'; end if;

  if p_acao = 'iniciar' then
    if l.status <> 'fila' then raise exception 'Só uma lavagem na fila pode ser iniciada.'; end if;
    v_livres := public._lavagem_maquinas_livres(l.id);
    if v_livres < 1 then
      raise exception 'Todas as máquinas estão ocupadas. Conclua uma lavagem para iniciar a próxima.';
    end if;
    -- Ocupa uma máquina por lote, até as livres.
    update public.lavagens set status = 'lavando', iniciada_em = now(),
      lotes = coalesce(lotes, public._lavagem_lotes(valor)),
      maquinas = least(coalesce(lotes, public._lavagem_lotes(valor)), v_livres)
    where id = l.id;
  elsif p_acao = 'secar' then
    if l.status <> 'lavando' then raise exception 'Só uma lavagem em andamento vai para a secagem.'; end if;
    update public.lavagens set status = 'secando', secagem_em = now() where id = l.id;
  elsif p_acao = 'concluir' then
    if l.status not in ('lavando', 'secando') then raise exception 'Só uma lavagem em andamento pode ser concluída.'; end if;
    update public.lavagens set status = 'concluida', concluida_em = now() where id = l.id;
  elsif p_acao = 'voltar' then
    if l.status = 'lavando' then update public.lavagens set status = 'fila', iniciada_em = null, maquinas = null where id = l.id;
    elsif l.status = 'secando' then update public.lavagens set status = 'lavando', secagem_em = null where id = l.id;
    elsif l.status = 'concluida' then
      v_livres := public._lavagem_maquinas_livres(l.id);
      if v_livres < 1 then
        raise exception 'Todas as máquinas estão ocupadas. Conclua uma lavagem antes de desfazer esta conclusão.';
      end if;
      update public.lavagens set status = case when secagem_em is null then 'lavando' else 'secando' end, concluida_em = null,
        maquinas = least(coalesce(maquinas, 1), v_livres)
      where id = l.id;
    else raise exception 'Não há etapa para desfazer.'; end if;
  elsif p_acao = 'cancelar' then
    if l.status in ('concluida', 'cancelada') then raise exception 'Esta lavagem já foi encerrada.'; end if;
    if length(v_motivo) < 3 then raise exception 'Informe o motivo do cancelamento.'; end if;
    update public.lavagens set status = 'cancelada', cancelada_em = now(), cancelada_motivo = v_motivo where id = l.id;
  elsif p_acao = 'reabrir' then
    if l.status <> 'cancelada' then raise exception 'Só uma lavagem cancelada pode ser reaberta.'; end if;
    update public.lavagens set status = 'fila', cancelada_em = null, cancelada_motivo = null, iniciada_em = null,
      secagem_em = null, posicao = coalesce((select max(posicao) from public.lavagens), 0) + 1
    where id = l.id;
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
  v_venda := public.registrar_venda(
    jsonb_build_array(jsonb_build_object('produto_id', p.id, 'quantidade', v_qtd)),
    v_parceria,
    case when l.com_parceria then null else l.nome end,
    left('Lavagem #' || l.numero || ' · ID ' || l.id_cliente || coalesce(' · ' || l.observacao, ''), 300));
  perform set_config('bd.venda_lavagem', 'off', true);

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

revoke execute on function public.salvar_lavagem(uuid, uuid, text, text, text, numeric, boolean, uuid, text, uuid) from public, anon;
revoke execute on function public.lavagem_acao(uuid, text, text) from public, anon;
grant execute on function public.salvar_lavagem(uuid, uuid, text, text, text, numeric, boolean, uuid, text, uuid) to authenticated;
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


-- Impressoras, máximo por impressora e segundos por rodada, para as páginas.
create or replace function public.fabricacao_config()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object('impressoras', coalesce(c.fabricacao_impressoras, 1), 'maximo', coalesce(c.fabricacao_max_impressora, 5),
                            'segundos', coalesce(c.fabricacao_segundos, 5))
  from (select 1) x left join public.configuracoes c on c.id = 1;
$$;
revoke execute on function public.fabricacao_config() from public, anon;
grant execute on function public.fabricacao_config() to authenticated;

-- Impressoras livres agora (cada pedido em andamento ocupa as suas).
create or replace function public._mochila_impressoras_livres(p_exceto uuid default null)
returns int
language sql stable
set search_path = public
as $$
  select coalesce((select fabricacao_impressoras from public.configuracoes where id = 1), 1)
       - coalesce((select sum(coalesce(impressoras, 1)) from public.mochilas
                   where status = 'fabricando' and id is distinct from p_exceto), 0)::int;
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
  v_max int := coalesce((select fabricacao_max_impressora from public.configuracoes where id = 1), 5);
  v_seg int := coalesce((select fabricacao_segundos from public.configuracoes where id = 1), 5);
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

  if p_id is null then
    insert into public.mochilas (produto_id, produto_nome, quantidade, nome, observacao, materiais, lotes, segundos, posicao,
                                 com_parceria, parceria_id, parceria_nome, criado_por_id, criado_por_nome)
    values (v_produto.id, v_produto.nome, p_quantidade, v_nome, v_obs, v_mat, ceil(p_quantidade::numeric / v_max)::int, v_seg,
            coalesce((select max(posicao) from public.mochilas), 0) + 1,
            v_com, v_parceria.id, v_parceria.nome,
            v_vendedor.id, coalesce(v_vendedor.nome_discord, v_vendedor.nome))
    returning * into m;
  else
    update public.mochilas set produto_id = v_produto.id, produto_nome = v_produto.nome,
      quantidade = p_quantidade, nome = v_nome, observacao = v_obs, materiais = v_mat,
      lotes = ceil(p_quantidade::numeric / v_max)::int, segundos = v_seg,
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
  v_livres int;
  v_motivo text;
begin
  perform public._exigir_vendedor();
  if not public.tem_permissao('gerenciar_mochilas') then raise exception 'Seu perfil não gerencia a fila de mochilas.'; end if;
  select * into m from public.mochilas where id = p_id for update;
  if m.id is null then raise exception 'Pedido não encontrado.'; end if;

  if p_acao = 'iniciar' then
    if m.status <> 'fila' then raise exception 'Só um pedido na fila pode ser iniciado.'; end if;
    v_livres := public._mochila_impressoras_livres(m.id);
    if v_livres < 1 then
      raise exception 'Todas as impressoras estão ocupadas. Conclua um pedido para iniciar o próximo.';
    end if;
    update public.mochilas set status = 'fabricando', iniciada_em = now(), impressoras = least(greatest(lotes, 1), v_livres) where id = m.id;
  elsif p_acao = 'concluir' then
    if m.status <> 'fabricando' then raise exception 'Só um pedido em fabricação pode ser concluído.'; end if;
    update public.mochilas set status = 'concluida', concluida_em = now() where id = m.id;
  elsif p_acao = 'voltar' then
    if m.status = 'fabricando' then
      update public.mochilas set status = 'fila', iniciada_em = null, impressoras = null where id = m.id;
    elsif m.status = 'concluida' then
      if m.venda_id is not null then raise exception 'Este pedido já tem a venda #% registrada: não dá para desfazer a conclusão.', m.venda_numero; end if;
      v_livres := public._mochila_impressoras_livres(m.id);
      if v_livres < 1 then
        raise exception 'Todas as impressoras estão ocupadas. Conclua um pedido antes de desfazer esta conclusão.';
      end if;
      update public.mochilas set status = 'fabricando', concluida_em = null, impressoras = least(coalesce(impressoras, 1), v_livres) where id = m.id;
    else
      raise exception 'Não há etapa para desfazer.';
    end if;
  elsif p_acao = 'cancelar' then
    if m.status in ('concluida', 'cancelada') then raise exception 'Este pedido já foi encerrado.'; end if;
    v_motivo := nullif(left(btrim(coalesce(p_motivo, '')), 300), '');
    if v_motivo is null or length(v_motivo) < 3 then raise exception 'Informe o motivo do cancelamento.'; end if;
    update public.mochilas set status = 'cancelada', cancelada_em = now(), cancelada_motivo = v_motivo,
      iniciada_em = null, impressoras = null where id = m.id;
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
-- Agendamentos
-- -----------------------------------------------------------------------------

-- Relatório semanal: confere a cada 5 minutos se chegou o dia e o horário escolhidos na aba Discord.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-relatorio-semanal';
select cron.schedule('bluedragons-relatorio-semanal', '*/5 * * * *', 'select public._relatorio_automatico()');

-- Nomes do Discord: aplica as respostas anteriores e pede os nomes de novo a cada 10 minutos.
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

-- Novidades com mais de 90 dias saem da lista.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-limpar-novidades';
select cron.schedule('bluedragons-limpar-novidades', '30 7 * * *', $$delete from public.novidades where criado_em < now() - interval '90 days' or (not publicada and criado_em < now() - interval '1 day')$$);

-- Logs de login com mais de 30 dias saem da lista.
select cron.unschedule(jobid) from cron.job where jobname = 'bluedragons-limpar-logs-login';
select cron.schedule('bluedragons-limpar-logs-login', '40 7 * * *', $$delete from public.login_logs where criado_em < now() - interval '30 days'$$);
