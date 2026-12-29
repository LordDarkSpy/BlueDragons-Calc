(function () {
  const { db, esc, formatarValor } = BD;
  const $ = (id) => document.getElementById(id);

  if (!db) {
    BD.mostrarErroConfig($('principal'));
    return;
  }

  const cache = { vendedores: [], parcerias: [], produtos: [], perfis: [] };
  let semanaInicio = BD.inicioSemana(new Date());
  let relatorioAtual = null;
  let meuDiscordId = null;
  let meuPerfil = {};
  // O líder pode tudo; os outros, o que o perfil deles libera (o banco confere de novo em cada ação).
  const pode = (permissao) => BD.pode(meuPerfil, permissao);
  // Tudo o que um perfil pode liberar (mesma lista de _permissoes_validas no banco).
  const PERMISSOES = [
    { grupo: 'Páginas', itens: [
      { id: 'ver_calculadora', nome: '🧮 Calculadora (ver e simular)' },
      { id: 'ver_ranking', nome: '🏆 Ranking' },
      { id: 'ver_vendas', nome: '🧾 Histórico de vendas (botão na calculadora)' },
      { id: 'ver_lavagens', nome: '🏭 Fabricação (filas de lavagem e de mochilas)' },
      { id: 'ver_painel', nome: '⚙️ Painel (entrar)' },
    ] },
    { grupo: 'Abas do painel', dica: 'Só valem com "Painel" marcado.', itens: [
      { id: 'ver_relatorio', nome: '📊 Relatório semanal', requer: 'ver_painel' },
      { id: 'ver_usuarios', nome: '👤 Usuários', requer: 'ver_painel' },
      { id: 'ver_parcerias', nome: '🤝 Parcerias', requer: 'ver_painel' },
      { id: 'ver_produtos', nome: '📦 Produtos', requer: 'ver_painel' },
      { id: 'ver_gestao', nome: '🛡️ Gestão (só ver)', requer: 'ver_painel' },
    ] },
    { grupo: 'Ações', itens: [
      { id: 'registrar_venda', nome: '🛒 Realizar vendas (sem isto, a calculadora só simula)', requer: 'ver_calculadora' },
      { id: 'editar_parcerias', nome: 'Cadastrar e editar parcerias', requer: 'ver_parcerias' },
      { id: 'encerrar_parceria', nome: 'Encerrar / reativar parcerias', requer: 'ver_parcerias' },
      { id: 'registrar_pagamento', nome: 'Registrar pagamentos', requer: 'ver_relatorio' },
      { id: 'cancelar_venda', nome: 'Cancelar / reativar vendas', requer: 'ver_vendas' },
      { id: 'gerenciar_vendedores', nome: 'Cadastrar e editar usuários', requer: 'ver_usuarios' },
      { id: 'aprovar_cadastros', nome: '📥 Aprovar / recusar pedidos de cadastro', requer: 'ver_usuarios' },
      { id: 'gerenciar_produtos', nome: 'Cadastrar e editar produtos e preços', requer: 'ver_produtos' },
      { id: 'enviar_notificacoes', nome: '📢 Enviar notificações (aba Gestão)', requer: 'ver_gestao' },
      { id: 'agendar_lavagem', nome: '🫧 Agendar lavagens (calculadora e fila)', requer: 'ver_lavagens' },
      { id: 'gerenciar_lavagens', nome: '🫧 Gerenciar a fila de lavagem (ordem, etapas, editar e cancelar)', requer: 'ver_lavagens' },
      { id: 'agendar_mochila', nome: '🖨️ Adicionar à fila de craft (impressoras 3D)', requer: 'ver_lavagens' },
      { id: 'gerenciar_mochilas', nome: '🖨️ Gerenciar a fila de craft (ordem, iniciar, concluir, editar e cancelar)', requer: 'ver_lavagens' },
    ] },
    { grupo: 'Ações e P1', dica: 'Os botões ⚔️ Ações e 🏎️ P1 do menu só aparecem para quem tem a permissão de cada um (ex.: ligue o perfil ao cargo do Discord).', itens: [
      { id: 'registrar_acao', nome: '⚔️ Ações: ver e registrar (Elites de ação)' },
      { id: 'registrar_p1', nome: '🏎️ P1: ver e registrar' },
      { id: 'gerenciar_registros', nome: '✖ Cancelar ações / entradas de P1 (nas áreas que vê)' },
    ] },
  ];
  // Cada permissão com "requer" só pode ser marcada quando a outra estiver marcada (ex.: Gestão precisa do Painel).
  const PERMISSAO_INFO = Object.fromEntries(PERMISSOES.flatMap((g) => g.itens).map((i) => [i.id, i]));

  // Desmarca e trava (meio apagadas) as permissões cujo requisito não está marcado. Repete até estabilizar,
  // porque desmarcar uma pode travar outras (Painel → Gestão → Enviar notificações).
  function aplicarRequisitos(card, leitura) {
    let mudou = true;
    while (mudou) {
      mudou = false;
      card.querySelectorAll('[data-permissao]').forEach((caixa) => {
        const req = PERMISSAO_INFO[caixa.dataset.permissao]?.requer;
        if (!req) return;
        const pai = card.querySelector(`[data-permissao="${req}"]`);
        const liberada = !!(pai && pai.checked);
        if (!liberada && caixa.checked) { caixa.checked = false; mudou = true; }
        caixa.disabled = leitura || !liberada;
        const rotulo = caixa.closest('label');
        rotulo.classList.toggle('permissao-bloqueada', !liberada);
        rotulo.title = liberada ? '' : `Marque antes: ${PERMISSAO_INFO[req].nome}`;
      });
    }
  }

  // Permissão que cada aba exige (a do Discord é só do DEV).
  const ABA_PERMISSAO = { relatorio: 'ver_relatorio', vendedores: 'ver_usuarios', parcerias: 'ver_parcerias', produtos: 'ver_produtos', gestao: 'ver_gestao' };

  // ================================================================ autenticação

  async function verificarAcesso() {
    const { data: { session } } = await db.auth.getSession();
    $("form-login").hidden = true;
    $("sem-permissao").hidden = true;
    $("app").hidden = true;
    $("sair").hidden = !session;
    $("usuario-admin").hidden = !session;

    if (!session) {
      $("form-login").hidden = false;
      return;
    }

    let perfil;
    try {
      perfil = await BD.perfil();
    } catch (erro) {
      $("form-login").hidden = false;
      $("login-erro").hidden = false;
      $("login-erro").textContent = BD.mensagemErro(erro);
      return;
    }
    $("usuario-admin").textContent = perfil.nome || perfil.apelido || session.user.email || "";
    meuDiscordId = perfil.discord_id;
    meuPerfil = perfil;
    BD.ajustarLinksTopo(perfil);
    if (!perfil.admin) {
      $("sem-permissao-texto").innerHTML = perfil.cadastrado
        ? 'O seu perfil não tem acesso ao painel. Peça à liderança para ajustar o seu perfil (aba Gestão → Perfis).'
        : perfil.solicitacao && perfil.solicitacao.status === 'pendente'
          ? 'Seu pedido de cadastro está aguardando a aprovação da liderança.'
          : 'Sua conta do Discord ainda não tem cadastro. <a href="./">Peça o acesso na calculadora</a>.';
      $("sem-permissao-id").value = perfil.discord_id || "";
      $("sem-permissao").hidden = false;
      return;
    }
    $("app").hidden = false;
    iniciarPainel();
    BD.novidades(perfil);
  }

  $("login-entrar").addEventListener("click", async () => {
    const botao = $("login-entrar");
    botao.disabled = true;
    botao.textContent = "⏳ Abrindo o Discord…";
    try {
      await BD.entrarComDiscord();
    } catch (erro) {
      botao.disabled = false;
      botao.textContent = "Entrar com Discord";
      $("login-erro").hidden = false;
      $("login-erro").textContent = BD.mensagemErro(erro);
    }
  });

  async function sair() {
    await BD.sair();
    painelIniciado = false;
    verificarAcesso();
  }
  $('sair').addEventListener('click', sair);
  $('sair-sem-permissao').addEventListener('click', sair);

  // ================================================================ abas

  const carregadores = {
    relatorio: carregarRelatorio,
    vendedores: carregarVendedores,
    parcerias: carregarParcerias,
    produtos: carregarProdutos,
    gestao: carregarGestao,
    dev: () => Promise.all([carregarConfig(), carregarLogsLogin(), carregarExpurgo()]),
  };
  // Pode abrir a aba? (DEV — Discord e opções gerais, logs de login e expurgo: só o DEV, definido no banco)
  const podeAba = (nome) => (nome === 'dev' ? !!meuPerfil.dev
    : pode(ABA_PERMISSAO[nome]));
  const abasLiberadas = () => Object.keys(carregadores).filter(podeAba);

  function abrirAba(nome) {
    if (!podeAba(nome)) nome = abasLiberadas()[0];
    if (!nome) return;
    document.querySelectorAll('[data-aba]').forEach((b) => b.setAttribute('aria-selected', String(b.dataset.aba === nome)));
    Object.keys(carregadores).forEach((aba) => { $(`aba-${aba}`).hidden = aba !== nome; });
    BD.salvar('bluedragons-aba', nome);
    carregadores[nome]();
  }

  document.querySelectorAll('[data-aba]').forEach((b) => b.addEventListener('click', () => abrirAba(b.dataset.aba)));

  let painelIniciado = false;
  async function iniciarPainel() {
    if (painelIniciado) return;
    painelIniciado = true;
    // Mostra só o que a pessoa pode usar.
    document.querySelectorAll('[data-aba]').forEach((b) => { b.hidden = !podeAba(b.dataset.aba); });
    $('sem-abas').hidden = abasLiberadas().length > 0;
    document.querySelector('[data-novo="vendedor"]').hidden = !pode('gerenciar_vendedores');
    document.querySelector('[data-novo="produto"]').hidden = !pode('gerenciar_produtos');
    document.querySelector('[data-novo="parceria"]').hidden = !pode('editar_parcerias');
    $('relatorio-discord').hidden = !pode('ver_relatorio');
    await Promise.all([carregarListasBase(), carregarConfig()]);
    const salva = BD.lerSalvo('bluedragons-aba');
    abrirAba(carregadores[salva] ? salva : abasLiberadas()[0]);
    // Avisa dos pedidos de cadastro aguardando (e confere de novo a cada 2 minutos).
    contarSolicitacoes().then((n) => {
      if (n) BD.toast(`📥 ${n} pedido${n === 1 ? '' : 's'} de cadastro aguardando aprovação (aba Usuários).`);
    });
    setInterval(() => { if (!document.hidden) contarSolicitacoes(); }, 120000);
  }

  async function carregarListasBase() {
    const [ve, pa, pr, pf] = await Promise.all([
      db.from('vendedores').select('id, nome, discord_id, admin, ativo, criado_em, nome_discord, no_servidor, nome_discord_em, cargos, avatar, id_pagamento, perfil_id').order('nome'),
      db.from('parcerias').select('*').order('nome'),
      db.from('produtos').select('*').order('ordem').order('nome'),
      db.from('perfis').select('*').order('ordem').order('nome'),
    ]);
    cache.vendedores = ve.data || [];
    cache.parcerias = pa.data || [];
    cache.produtos = pr.data || [];
    cache.perfis = pf.data || [];
  }

  function erroNaTabela(container, erro) {
    container.innerHTML = `<p class="status erro">${esc(BD.mensagemErro(erro))}</p>`;
  }

  function etiquetaAtivo(ativo) {
    return ativo ? '<span class="etiqueta ativo">Ativo</span>' : '<span class="etiqueta inativo">Inativo</span>';
  }

  function baixarCSV(nome, linhas) {
    const csv = linhas.map((l) => l.map((c) => {
      const t = String(c ?? '');
      return /[";\n]/.test(t) ? `"${t.replace(/"/g, '""')}"` : t;
    }).join(';')).join('\r\n');
    const blob = new Blob(['﻿' + csv], { type: 'text/csv;charset=utf-8' });
    const link = document.createElement('a');
    link.href = URL.createObjectURL(blob);
    link.download = nome;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
  }

  // ================================================================ relatório semanal

  function tabelaRanking(lista, comIcone) {
    if (!lista.length) return '<p class="vazio">Sem vendas no período.</p>';
    const maior = Math.max(...lista.map((x) => Number(x.total)), 1);
    return `<table>
      <thead><tr><th>Nome</th><th class="num">Qtd.</th><th class="num">Total</th></tr></thead>
      <tbody>${lista.map((x) => `
        <tr>
          <td>${comIcone ? `<span class="rel-produto"><span class="produto-tabela-icone">${BD.iconeProduto(x, 'produto-img-pequena')}</span>${esc(x.nome)}</span>` : esc(x.nome)}
            <div class="barra-progresso"><span style="width:${(Number(x.total) / maior) * 100}%"></span></div></td>
          <td class="num">${Number(x.quantidade).toLocaleString('pt-BR')}</td>
          <td class="num">${formatarValor(x.total)}</td>
        </tr>`).join('')}
      </tbody></table>`;
  }

  async function carregarRelatorio() {
    const fim = BD.somarDias(semanaInicio, 6);
    $('semana-titulo').textContent = `${BD.dataBR(BD.dataISO(semanaInicio))} a ${BD.dataBR(BD.dataISO(fim))}`;
    $('semana-proxima').disabled = semanaInicio >= BD.inicioSemana(new Date());
    ['vendedores', 'acoes', 'p1', 'pagamentos', 'parcerias', 'produtos', 'lavagens', 'craft', 'previsao-produtos', 'previsao-craft'].forEach((t) => { $(`rel-${t}`).innerHTML = '<p class="carregando">Carregando…</p>'; });

    const anterior = BD.somarDias(semanaInicio, -7);
    const [atual, passada] = await Promise.all([
      db.rpc('relatorio_periodo', { p_inicio: BD.dataISO(semanaInicio), p_fim: BD.dataISO(fim) }),
      db.rpc('relatorio_periodo', { p_inicio: BD.dataISO(anterior), p_fim: BD.dataISO(BD.somarDias(anterior, 6)) }),
    ]);
    if (atual.error) {
      ['vendedores', 'acoes', 'p1', 'pagamentos', 'parcerias', 'produtos', 'lavagens', 'craft', 'previsao-produtos', 'previsao-craft'].forEach((t) => erroNaTabela($(`rel-${t}`), atual.error));
      return;
    }
    const r = atual.data;
    relatorioAtual = r;
    const total = Number(r.total);
    $('kpi-total').textContent = formatarValor(total);
    $('kpi-quantidade').textContent = r.quantidade;
    $('kpi-com').textContent = formatarValor(r.total_com_parceria);
    $('kpi-sem').textContent = formatarValor(r.total_sem_parceria);

    const totalPassado = passada.data ? Number(passada.data.total) : 0;
    if (totalPassado > 0) {
      const variacao = ((total - totalPassado) / totalPassado) * 100;
      $('kpi-variacao').textContent = `${variacao >= 0 ? '▲' : '▼'} ${Math.abs(variacao).toFixed(0)}% vs. semana anterior`;
      $('kpi-variacao').style.color = variacao >= 0 ? 'var(--verde)' : 'var(--vermelho)';
    } else {
      $('kpi-variacao').textContent = '';
    }

    const pct = Math.round(Number(r.percentual_comissao || 0) * 1000) / 10;
    $('kpi-comissao').textContent = formatarValor(r.comissao);
    $('kpi-pct').textContent = `${pct}% por vendedor`;
    // Ações e metas de P1: o bônus vai para quem registrou, junto com a comissão.
    const ac = r.acoes || {};
    const p1 = r.metas_p1 || {};
    const pctTexto = (x) => `${Math.round(Number(x || 0) * 1000) / 10}%`;
    $('kpi-acoes').textContent = formatarValor(ac.valor);
    $('kpi-acoes-detalhe').textContent = `${Number(ac.quantidade) || 0} ação(ões) · ${Number(ac.vitorias) || 0} vitória(s) · ${Number(ac.empates) || 0} empate(s) · custo ${formatarValor(ac.custo)} · ${Number(ac.lucro) < 0 ? 'prejuízo' : 'lucro'} ${formatarValor(Math.abs(Number(ac.lucro) || 0))} · bônus ${formatarValor(ac.bonus)} (${pctTexto(r.percentual_bonus_acao)})`
      + (Number(r.meta_acao) > 0 ? ` · meta ${formatarValor(r.meta_acao)}` : '');
    $('kpi-p1').textContent = formatarValor(p1.valor);
    $('kpi-p1-detalhe').textContent = `${Number(p1.quantidade) || 0} entrada(s) · limpo ${formatarValor(p1.limpo)} · custo ${formatarValor(p1.custo)} · ${Number(p1.lucro) < 0 ? 'prejuízo' : 'lucro'} ${formatarValor(Math.abs(Number(p1.lucro) || 0))} · 🏦 no painel ${formatarValor(p1.limpo)} · bônus ${formatarValor(p1.bonus)} (${pctTexto(r.percentual_bonus_p1)})`
      + (Number(r.meta_p1) > 0 ? ` · meta ${formatarValor(r.meta_p1)}` : '');
    renderizarVendedores(r);
    renderizarMetas('rel-acoes', r.acao_metas, r.meta_acao, ac.bonus, 'Nenhuma ação no período.');
    renderizarMetas('rel-p1', r.p1_metas, r.meta_p1, p1.bonus, 'Nenhuma meta de P1 no período.', p1);
    renderizarContasP1(r.p1_itens, p1.pendente);
    $('kpi-a-pagar').textContent = formatarValor(r.a_pagar ?? r.comissao);

    renderizarPagamentos(r);
    $('rel-parcerias').innerHTML = tabelaRanking(r.por_parceria);
    $('rel-produtos').innerHTML = tabelaRanking(r.por_produto, true);
    // Serviço de lavagem da semana (vendas registradas ao concluir a lavagem).
    const lav = r.lavagens || {};
    $('rel-lavagens').innerHTML = Number(lav.quantidade) > 0
      ? `<table><tbody>${[
          ['🏦 Organização', formatarValor(lav.painel)],
          ['💵 Cliente', formatarValor(lav.cliente)],
          ['💸 Custo', formatarValor(lav.custos)],
        ].map(([a, b]) => `<tr><td>${a}</td><td class="num"><strong>${b}</strong></td></tr>`).join('')}</tbody>
          <tfoot><tr><td>Valor lavado</td><td class="num">${formatarValor(lav.bruto)}</td></tr></tfoot></table>`
      : '<p class="vazio">Nenhuma lavagem vendida no período.</p>';
    $('rel-craft').innerHTML = (r.craft || []).length
      ? `<table><thead><tr><th>Material</th><th class="num">Quantidade</th></tr></thead>
          <tbody>${r.craft.map((x) => `<tr><td>${esc(x.nome)}</td><td class="num"><strong>${Number(x.quantidade).toLocaleString('pt-BR')}</strong></td></tr>`).join('')}</tbody></table>`
      : '<p class="vazio">Nenhum material usado no período.</p>';
    renderizarPrevisao(r.previsao);
  }

  // Previsão da semana seguinte: vendas esperadas por produto e materiais de craft.
  function renderizarPrevisao(pv) {
    const produtos = (pv && pv.produtos) || [];
    $('rel-previsao-periodo').textContent = pv
      ? `${BD.dataBR(pv.inicio)} a ${BD.dataBR(pv.fim)}${pv.semanas ? ` · base: ${pv.semanas} semana${pv.semanas === 1 ? '' : 's'}` : ''}` : '';
    if (!produtos.length) {
      $('rel-previsao-produtos').innerHTML = '<p class="vazio">Ainda não há semanas completas com vendas para prever.</p>';
      $('rel-previsao-craft').innerHTML = '';
      return;
    }
    $('rel-previsao-produtos').innerHTML = `<table>
      <thead><tr><th>Produto</th><th class="num">Qtd. esperada</th><th class="num">Total esperado</th></tr></thead>
      <tbody>${produtos.map((x) => `<tr>
        <td><span class="rel-produto"><span class="produto-tabela-icone">${BD.iconeProduto(x, 'produto-img-pequena')}</span>${esc(x.nome)}</span></td>
        <td class="num">${x.servico ? `${formatarValor(x.bruto)} lavado` : Number(x.quantidade).toLocaleString('pt-BR')}</td>
        <td class="num"><strong>${formatarValor(x.total)}</strong></td></tr>`).join('')}
      </tbody>
      <tfoot><tr><th>Total</th><th></th><th class="num">${formatarValor(pv.total)}</th></tr></tfoot></table>`;
    $('rel-previsao-craft').innerHTML = (pv.craft || []).length
      ? `<table><thead><tr><th>Material</th><th class="num">Quantidade</th></tr></thead>
          <tbody>${pv.craft.map((x) => `<tr><td>${esc(x.nome)}</td><td class="num"><strong>${Number(x.quantidade).toLocaleString('pt-BR')}</strong></td></tr>`).join('')}</tbody></table>`
      : '<p class="vazio">Os produtos esperados não têm craft cadastrado.</p>';
  }

  function dataHoraBR(iso) {
    return new Date(iso).toLocaleString('pt-BR', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' });
  }

  // Valor da semana de cada um: comissão das vendas + bônus das ações e das metas de P1.
  const aPagar = (x) => Number(x.a_pagar ?? x.comissao) || 0;

  function situacaoPagamento(x) {
    const comissao = aPagar(x);
    const pago = Number(x.pago) || 0;
    const pendente = Number(x.pendente) || 0;
    if (comissao <= 0) return { html: '<span class="etiqueta sem-valor">Sem valor a pagar</span>', pendente: 0 };
    const info = x.pago_em ? `<span class="pagamento-info">${esc(dataHoraBR(x.pago_em))}${x.pago_por ? ' · ' + esc(x.pago_por) : ''}</span>` : '';
    if (pendente <= 0) return { html: `<span class="etiqueta pago">✅ Pago</span>${info}`, pendente: 0 };
    if (pago > 0) {
      return { html: `<span class="etiqueta pendente">⏳ Falta ${esc(formatarValor(pendente))}</span><span class="pagamento-info">Já pago ${esc(formatarValor(pago))}</span>`, pendente };
    }
    return { html: '<span class="etiqueta pendente">⏳ Pendente</span>', pendente };
  }

  // Vendedores: só quem vendeu na semana (ações e P1 têm seção própria).
  function renderizarVendedores(r) {
    const lista = (r.por_vendedor || []).filter((x) => Number(x.quantidade) > 0);
    $('rel-vendedores').innerHTML = lista.length
      ? `<table>
      <thead><tr><th>Nome</th><th class="num">Vendas</th><th class="num">Total vendido</th><th class="num">Comissão</th></tr></thead>
      <tbody>${lista.map((x) => `<tr><td><strong>${esc(x.nome)}</strong></td><td class="num">${x.quantidade}</td>
        <td class="num">${formatarValor(x.total)}</td><td class="num">${formatarValor(x.comissao)}</td></tr>`).join('')}</tbody>
      <tfoot><tr><th>Total</th><th class="num">${r.quantidade}</th><th class="num">${formatarValor(r.total)}</th><th class="num">${formatarValor(r.comissao)}</th></tr></tfoot></table>`
      : '<p class="vazio">Nenhuma venda no período.</p>';
  }

  // Ações e P1: quanto cada pessoa somou na semana e, se houver meta, se atingiu (só recebe o bônus quem atingiu).
  // Com "custos" (P1): também o custo dos produtos pegos e o lucro ou prejuízo de cada um.
  function renderizarMetas(id, lista, meta, bonusTotal, vazio, custos) {
    const resultado = (v) => `<span class="status ${Number(v) < 0 ? 'erro' : 'ok'}">${Number(v) < 0 ? '📉 −' : '📈 '}${formatarValor(Math.abs(Number(v) || 0))}</span>`;
    const m = Number(meta) || 0;
    $(id).innerHTML = (lista || []).length
      ? `<table>
      <thead><tr><th>Nome</th><th class="num">Qtd.</th><th class="num">Somado</th>${custos ? '<th class="num">Limpo</th><th class="num">Itens pegos</th><th class="num">Lucro / prejuízo</th>' : ''}${m > 0 ? '<th>Meta</th>' : ''}<th class="num">Bônus</th></tr></thead>
      <tbody>${lista.map((x) => `<tr><td><strong>${esc(x.nome)}</strong></td><td class="num">${Number(x.quantidade) || 0}</td>
        <td class="num">${formatarValor(x.entregue)}</td>
        ${custos ? `<td class="num">${formatarValor(x.limpo)}</td><td class="num">${formatarValor(x.custo)}</td><td class="num">${resultado(x.lucro)}</td>` : ''}
        ${m > 0 ? `<td>${x.atingiu ? '<span class="status ok">✅ atingiu</span>' : `<span class="status erro">falta ${formatarValor(m - Number(x.entregue))}</span>`}</td>` : ''}
        <td class="num">${x.atingiu ? formatarValor(x.bonus) : '—'}</td></tr>`).join('')}</tbody>
      <tfoot><tr>${custos ? `<th colspan="2">Total</th><th class="num">${formatarValor(custos.valor)}</th><th class="num">${formatarValor(custos.limpo)}</th><th class="num">${formatarValor(custos.custo)}</th><th class="num">${resultado(custos.lucro)}</th>${m > 0 ? '<th></th>' : ''}`
        : `<th colspan="${m > 0 ? 4 : 3}">Total de bônus</th>`}<th class="num">${formatarValor(bonusTotal || 0)}</th></tr></tfoot></table>`
      : `<p class="vazio">${vazio}</p>`;
  }

  // Itens da facção com os P1: o que cada um pegou, usou e perdeu na semana e o que ficou sem prestação de contas.
  function renderizarContasP1(lista, pendente) {
    const n = (x) => Number(x || 0).toLocaleString('pt-BR');
    $('rel-p1-itens').innerHTML = (lista || []).length ? `<h3>🧾 Prestação de contas dos itens</h3><table>
      <thead><tr><th>P1</th><th>Item</th><th class="num">Pegou</th><th class="num">Usou</th><th class="num">Perdeu</th><th class="num">Falta prestar contas</th></tr></thead>
      <tbody>${lista.map((p) => p.itens.map((i, k) => `<tr><td>${k ? '' : `<strong>${esc(p.nome)}</strong>`}</td><td>${esc(i.nome)}</td>
        <td class="num">${n(i.retirados)}</td><td class="num">${n(i.usados)}</td><td class="num">${n(i.perdidos)}</td>
        <td class="num">${Number(i.saldo) > 0 ? `<span class="status erro">⚠️ ${n(i.saldo)} (${formatarValor(i.valor)})</span>` : '<span class="status ok">✅</span>'}</td></tr>`).join('')).join('')}</tbody>
      <tfoot><tr><th colspan="5">Total sem prestação de contas</th><th class="num">${formatarValor(pendente || 0)}</th></tr></tfoot></table>` : '';
  }

  function renderizarPagamentos(r) {
    const lista = r.por_vendedor || [];
    if (!lista.length) {
      $('rel-pagos').textContent = '';
      $('rel-pagamentos').innerHTML = '<p class="vazio">Sem vendas, ações ou metas de P1 no período.</p>';
      return;
    }
    const pagos = lista.filter((x) => aPagar(x) > 0 && Number(x.pendente) <= 0).length;
    const comComissao = lista.filter((x) => aPagar(x) > 0).length;
    const totalPendente = lista.reduce((s, x) => s + (Number(x.pendente) || 0), 0);
    $('rel-pagos').textContent = `${pagos} de ${comComissao} pago${comComissao === 1 ? '' : 's'}`
      + (totalPendente > 0 ? ` · falta pagar ${formatarValor(totalPendente)}` : '');

    $('rel-pagamentos').innerHTML = `<table class="tabela-pagamentos">
      <thead><tr><th>Nome</th><th class="num">Comissão</th><th class="num">Bônus ações</th><th class="num">Bônus P1</th><th class="num">Pagamento</th><th>Situação</th><th class="acao"></th></tr></thead>
      <tbody>${lista.map((x, i) => {
        const s = situacaoPagamento(x);
        const valor = (v) => (Number(v) > 0 ? formatarValor(v) : '—');
        return `<tr>
          <td><strong>${esc(x.nome)}</strong>${x.sem_cadastro ? '<br><span class="dica">sem cadastro no site (participante de ação)</span>' : ''}</td>
          <td class="num">${valor(x.comissao)}</td>
          <td class="num">${valor(x.bonus_acoes)}</td>
          <td class="num">${valor(x.bonus_p1)}</td>
          <td class="num"><strong>${formatarValor(aPagar(x))}</strong></td>
          <td>${s.html}</td>
          <td class="acao">${s.pendente > 0 && x.chave && pode('registrar_pagamento') ? `<button type="button" class="botao-sucesso botao-pequeno" data-pagar="${i}">💸 Pagar</button>` : ''}</td>
        </tr>`;
      }).join('')}
      </tbody>
      <tfoot><tr><th>Total</th><th class="num">${formatarValor(r.comissao)}</th>
        <th class="num">${formatarValor(r.acoes?.bonus || 0)}</th><th class="num">${formatarValor(r.metas_p1?.bonus || 0)}</th><th class="num">${formatarValor(r.a_pagar ?? r.comissao)}</th><th colspan="2"></th></tr></tfoot>
    </table>`;
  }

  // ---------------------------------------------------------------- pagamento

  let pagamentoAtual = null;

  $('rel-pagamentos').addEventListener('click', (e) => {
    const botao = e.target.closest('[data-pagar]');
    if (!botao || !relatorioAtual) return;
    const x = relatorioAtual.por_vendedor[Number(botao.dataset.pagar)];
    if (!x) return;
    pagamentoAtual = { chave: x.chave, semana: relatorioAtual.inicio, valor: Number(x.pendente) };
    $('pagamento-vendedor').textContent = x.nome;
    $('pagamento-semana').textContent = `Semana de ${BD.dataBR(relatorioAtual.inicio)} a ${BD.dataBR(relatorioAtual.fim)}`;
    $('pagamento-valor').textContent = formatarValor(x.pendente);
    const partes = [`comissão ${formatarValor(x.comissao)}`,
      Number(x.bonus_acoes) > 0 && `bônus de ações ${formatarValor(x.bonus_acoes)}`,
      Number(x.bonus_p1) > 0 && `bônus de P1 ${formatarValor(x.bonus_p1)}`].filter(Boolean).join(' + ');
    $('pagamento-ja-pago').textContent = Number(x.pago) > 0
      ? `Semana ${formatarValor(aPagar(x))} (${partes}) · já pago ${formatarValor(x.pago)}`
      : `${x.quantidade} venda${x.quantidade === 1 ? '' : 's'} · ${formatarValor(x.total)} vendido · ${partes}`;
    pagamentoAtual.id_pagamento = x.id_pagamento || '';
    $('pagamento-id').textContent = x.id_pagamento || 'não cadastrado';
    $('pagamento-id').classList.toggle('sem-id', !x.id_pagamento);
    $('pagamento-copiar-id').hidden = !x.id_pagamento;
    $('pagamento-copiar-id').textContent = '📋 Copiar ID';
    $('pagamento-copiar').textContent = '📋 Copiar valor';
    $('pagamento-copiar').classList.remove('copiado');
    $('pagamento-observacao').value = '';
    $('pagamento-erro').hidden = true;
    $('pagamento-registrar').disabled = false;
    BD.abrirModal($('modal-pagamento'), $('pagamento-copiar'));
  });

  $('pagamento-copiar-id').addEventListener('click', () => {
    if (!pagamentoAtual || !pagamentoAtual.id_pagamento) return;
    BD.copiar(pagamentoAtual.id_pagamento)
      .then(() => { $('pagamento-copiar-id').textContent = '✅ ID copiado!'; })
      .catch(() => { $('pagamento-copiar-id').textContent = 'Anote o ID acima'; });
  });

  $('pagamento-copiar').addEventListener('click', () => {
    if (!pagamentoAtual) return;
    BD.copiar(String(Math.round(pagamentoAtual.valor)))
      .then(() => { $('pagamento-copiar').textContent = '✅ Valor copiado!'; $('pagamento-copiar').classList.add('copiado'); })
      .catch(() => { $('pagamento-copiar').textContent = 'Não consegui copiar — anote o valor acima'; });
  });

  $('form-pagamento').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!pagamentoAtual) return;
    const botao = $('pagamento-registrar');
    botao.disabled = true;
    $('pagamento-erro').hidden = true;
    const { data, error } = await db.rpc('registrar_pagamento', {
      p_chave: pagamentoAtual.chave,
      p_semana_inicio: pagamentoAtual.semana,
      p_observacao: $('pagamento-observacao').value.trim() || null,
    });
    if (error) {
      botao.disabled = false;
      $('pagamento-erro').textContent = BD.mensagemErro(error);
      $('pagamento-erro').hidden = false;
      carregarRelatorio(); // o valor pode ter mudado (outro admin pagou, venda cancelada…)
      return;
    }
    BD.fecharModal($('modal-pagamento'));
    pagamentoAtual = null;
    BD.toast(`💸 Pagamento de ${formatarValor(data.valor)} registrado${data.notificado ? ' e avisado no Discord' : ''}.`, 'ok');
    carregarRelatorio();
  });

  $('pagamento-cancelar').addEventListener('click', () => BD.fecharModal($('modal-pagamento')));
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !$('modal-pagamento').hidden) BD.fecharModal($('modal-pagamento')); });

  $('semana-anterior').addEventListener('click', () => { semanaInicio = BD.somarDias(semanaInicio, -7); carregarRelatorio(); });
  $('semana-proxima').addEventListener('click', () => { semanaInicio = BD.somarDias(semanaInicio, 7); carregarRelatorio(); });
  $('semana-atual').addEventListener('click', () => { semanaInicio = BD.inicioSemana(new Date()); carregarRelatorio(); });

  $('relatorio-discord').addEventListener('click', async () => {
    const botao = $('relatorio-discord');
    botao.disabled = true;
    const { error } = await db.rpc('enviar_relatorio_discord', { p_inicio: BD.dataISO(semanaInicio) });
    botao.disabled = false;
    BD.toast(error ? BD.mensagemErro(error) : '📤 Relatório enviado para o Discord!', error ? 'erro' : 'ok');
  });

  $('relatorio-csv').addEventListener('click', () => {
    if (!relatorioAtual) return;
    const r = relatorioAtual;
    const linhas = [
      [`Relatório semanal ${BD.dataBR(r.inicio)} a ${BD.dataBR(r.fim)}`],
      ['Total vendido', r.total], ['Vendas', r.quantidade],
      ['Com parceria', r.total_com_parceria], ['Pista', r.total_sem_parceria], ['Comissões', r.comissao],
      ['Ações (ganho)', r.acoes?.valor || 0], ['Custo dos itens perdidos nas ações', r.acoes?.custo || 0], ['Lucro das ações (ganho - custo)', r.acoes?.lucro || 0], ['Bônus de ações', r.acoes?.bonus || 0],
      ['P1 (dinheiro sujo)', r.metas_p1?.valor || 0], ['Custo dos itens pegos pelos P1', r.metas_p1?.custo || 0], ['Dinheiro limpo dos P1 (após a lavagem de membro)', r.metas_p1?.limpo || 0], ['Lucro dos P1 (dinheiro limpo - custo)', r.metas_p1?.lucro || 0], ['Bônus de P1', r.metas_p1?.bonus || 0], ['A pagar (comissões + bônus)', r.a_pagar ?? r.comissao], [],
      ['Vendedor', 'Vendas', 'Total', 'Comissão'],
      ...r.por_vendedor.filter((x) => Number(x.quantidade) > 0).map((x) => [x.nome, x.quantidade, x.total, x.comissao]), [],
      ['Ações', 'Quantidade', 'Somado', 'Atingiu a meta', 'Bônus'],
      ...(r.acao_metas || []).map((x) => [x.nome, x.quantidade, x.entregue, x.atingiu ? 'Sim' : 'Não', x.bonus]), [],
      ['P1', 'Quantidade', 'Somado', 'Limpo', 'Itens pegos', 'Lucro', 'Atingiu a meta', 'Bônus'],
      ...(r.p1_metas || []).map((x) => [x.nome, x.quantidade, x.entregue, x.limpo || 0, x.custo || 0, x.lucro || 0, x.atingiu ? 'Sim' : 'Não', x.bonus]), [],
      ['Itens dos P1', 'Item', 'Pegou', 'Usou', 'Perdeu', 'Falta prestar contas', 'Valor'],
      ...(r.p1_itens || []).flatMap((p) => p.itens.map((i) => [p.nome, i.nome, i.retirados, i.usados, i.perdidos, i.saldo, i.valor])), [],
      ['Pagamentos', 'Comissão', 'Bônus ações', 'Bônus P1', 'Pagamento', 'Já pago', 'Situação'],
      ...r.por_vendedor.map((x) => [x.nome, x.comissao, x.bonus_acoes || 0, x.bonus_p1 || 0, aPagar(x), x.pago || 0,
        aPagar(x) <= 0 ? 'Sem valor' : Number(x.pendente) <= 0 ? 'Pago' : 'Pendente']), [],
      ['Parceria', 'Vendas', 'Total'], ...r.por_parceria.map((x) => [x.nome, x.quantidade, x.total]), [],
      ['Produto', 'Quantidade', 'Total', 'Craft usado'], ...r.por_produto.map((x) => [x.nome, x.quantidade, x.total, (x.craft || []).map((m) => `${m.quantidade} ${m.nome}`).join(' · ')]), [],
      ['Craft', 'Quantidade'], ...(r.craft || []).map((x) => [x.nome, x.quantidade]), [],
      ['Lavagem de dinheiro', 'Organização', 'Cliente', 'Custo', 'Valor lavado'],
      ['', r.lavagens?.painel || 0, r.lavagens?.cliente || 0, r.lavagens?.custos || 0, r.lavagens?.bruto || 0], [],
    ];
    const pv = r.previsao;
    if (pv && (pv.produtos || []).length) {
      linhas.push([`Previsão ${BD.dataBR(pv.inicio)} a ${BD.dataBR(pv.fim)} (média de ${pv.semanas} semana${pv.semanas === 1 ? '' : 's'})`],
        ['Produto', 'Quantidade esperada', 'Valor lavado esperado', 'Total esperado'],
        ...pv.produtos.map((x) => [x.nome, x.servico ? '' : x.quantidade, x.servico ? x.bruto : '', x.total]), [],
        ['Craft previsto', 'Quantidade'], ...(pv.craft || []).map((x) => [x.nome, x.quantidade]));
    }
    baixarCSV(`relatorio-${r.inicio}.csv`, linhas);
  });

  // ================================================================ modal de edição genérico

  let aoSalvar = null;

  function campoHTML(c) {
    const id = `campo-${c.nome}`;
    const valor = c.valor ?? '';
    if (c.tipo === 'html') return `<div class="largura-total"${c.id ? ` id="${c.id}"` : ''}>${c.html}</div>`;
    if (c.tipo === 'secao') {
      return `<div class="form-secao largura-total"${c.id ? ` id="${c.id}"` : ''}><h3>${esc(c.rotulo)}</h3>${c.dica ? `<p class="dica">${esc(c.dica)}</p>` : ''}</div>`;
    }
    if (c.tipo === 'craft') {
      return `<div class="largura-total">
        ${c.rotulo ? `<span class="rotulo">${esc(c.rotulo)}</span>` : ''}
        <div class="linha-craft linha-craft-cabecalho" aria-hidden="true"><span>Material</span><span>Qtd.</span><span></span><span>A cada</span><span></span><span></span></div>
        <div id="${id}" class="editor-craft"></div>
        <button type="button" class="botao botao-pequeno" data-craft-adicionar>+ Adicionar material</button>
        <datalist id="lista-materiais">${(c.sugestoes || []).map((n) => `<option value="${esc(n)}"></option>`).join('')}</datalist>
        ${c.dica ? `<p class="dica">${esc(c.dica)}</p>` : ''}</div>`;
    }
    if (c.tipo === 'checkbox') {
      return `<div class="largura-total campo-checkbox"><label class="checkbox"><input id="${id}" type="checkbox" ${valor ? 'checked' : ''}> ${esc(c.rotulo)}</label>${c.dica ? `<p class="dica">${esc(c.dica)}</p>` : ''}</div>`;
    }
    if (c.tipo === 'select') {
      return `<div class="${c.largo ? 'largura-total' : ''}${c.inicioLinha ? ' inicio-linha' : ''}">
        <label class="rotulo" for="${id}">${esc(c.rotulo)} ${c.obrigatorio ? '<span class="obrigatorio">*</span>' : ''}</label>
        <select id="${id}" ${c.desativado ? 'disabled' : ''}>${c.opcoes.map((o) => `<option value="${esc(o.valor)}" ${String(o.valor) === String(valor) ? 'selected' : ''}>${esc(o.texto)}</option>`).join('')}</select>
        ${c.dica ? `<p class="dica">${esc(c.dica)}</p>` : ''}</div>`;
    }
    const entrada = c.tipo === 'textarea'
      ? `<textarea id="${id}" maxlength="${c.max || 300}" rows="3">${esc(valor)}</textarea>`
      : `<input id="${id}" type="${c.tipo || 'text'}" value="${esc(valor)}" ${c.sugestoes ? `list="lista-${c.nome}"` : ''} ${c.max ? `maxlength="${c.max}"` : ''} ${c.min !== undefined ? `min="${c.min}"` : ''} ${c.passo ? `step="${c.passo}"` : ''} ${c.placeholder ? `placeholder="${esc(c.placeholder)}"` : ''} ${c.inputmode ? `inputmode="${c.inputmode}"` : ''} autocomplete="off">`;
    return `<div class="${c.largo ? 'largura-total' : ''}${c.inicioLinha ? ' inicio-linha' : ''}">
      <label class="rotulo" for="${id}">${esc(c.rotulo)} ${c.obrigatorio ? '<span class="obrigatorio">*</span>' : ''}</label>
      ${entrada}${c.sugestoes ? `<datalist id="lista-${c.nome}">${c.sugestoes.map((n) => `<option value="${esc(n)}"></option>`).join('')}</datalist>` : ''}${c.dica ? `<p class="dica">${esc(c.dica)}</p>` : ''}</div>`;
  }

  // ---- editor de craft: uma linha por material (escolher um existente ou digitar novo), a quantidade e a cada
  // quantas unidades do produto ela é gasta (1 = por unidade; ex.: 1 Solvente a cada 10.000 de Dinheiro Sujo).
  function adicionarLinhaCraft(caixa, m) {
    const linha = document.createElement('div');
    linha.className = 'linha-craft';
    linha.innerHTML = `<input type="text" class="craft-material" list="lista-materiais" maxlength="30" placeholder="Material (ex.: Ferro)" value="${esc((m && m.material) || '')}" autocomplete="off" aria-label="Material">
      <input type="number" class="craft-quantidade" min="0.0001" max="9999" step="any" value="${esc(String((m && m.quantidade) || 1))}" aria-label="Quantidade do material">
      <span class="craft-texto">a cada</span>
      <input type="number" class="craft-a-cada" min="1" max="1000000000" step="1" value="${esc(String((m && m.a_cada) || 1))}" aria-label="A cada quantas unidades do produto">
      <span class="craft-texto">und.</span>
      <button type="button" class="botao-perigo botao-pequeno" data-craft-remover aria-label="Remover material">×</button>`;
    caixa.appendChild(linha);
    return linha;
  }

  function lerCraft(caixa) {
    const conhecidos = materiaisConhecidos();
    const lista = [];
    caixa.querySelectorAll('.linha-craft').forEach((l) => {
      let material = l.querySelector('.craft-material').value.replace(/\s+/g, ' ').trim();
      if (!material) return;
      const qtd = Math.round(Number(String(l.querySelector('.craft-quantidade').value).replace(',', '.')) * 1e4) / 1e4;
      if (!(qtd > 0 && qtd <= 9999)) throw new Error(`A quantidade de "${material}" deve ser maior que 0 e até 9999 (pode ter decimais, ex.: 0,27).`);
      const aCada = Number(String(l.querySelector('.craft-a-cada').value || '1').replace(/\./g, ''));
      if (!Number.isInteger(aCada) || aCada < 1 || aCada > 1e9) throw new Error(`O "a cada" de "${material}" deve ser um número inteiro de unidades (1 = por unidade).`);
      const igual = conhecidos.find((x) => semAcento(x) === semAcento(material));
      if (igual) material = igual; // mantém a mesma escrita
      const ja = lista.find((x) => semAcento(x.material) === semAcento(material) && (x.a_cada || 1) === aCada);
      if (ja) ja.quantidade = Math.round((ja.quantidade + qtd) * 1e4) / 1e4; else lista.push({ material, quantidade: qtd, a_cada: aCada });
    });
    return lista;
  }

  function materiaisConhecidos() {
    const mapa = new Map();
    cache.produtos.forEach((p) => (p.craft || []).forEach((m) => { const k = semAcento(m.material); if (!mapa.has(k)) mapa.set(k, m.material); }));
    return [...mapa.values()].sort((a, b) => a.localeCompare(b, 'pt-BR'));
  }

  function categoriasConhecidas() {
    const mapa = new Map();
    cache.produtos.forEach((p) => { const k = semAcento(p.categoria); if (p.categoria && !mapa.has(k)) mapa.set(k, p.categoria); });
    if (![...mapa.keys()].some(categoriaServico)) mapa.set('servicos', 'Serviços');
    return [...mapa.values()].sort((a, b) => a.localeCompare(b, 'pt-BR'));
  }

  // Categoria "Serviços": o produto tem os valores brutos, as taxas da lavagem e da secagem e a taxa cobrada do cliente.
  function categoriaServico(cat) {
    return ['servico', 'servicos'].includes(semAcento(String(cat || '').trim()));
  }
  const pct = (v) => `${Number(v || 0).toLocaleString('pt-BR', { maximumFractionDigits: 2 })}%`;

  const textoCraft = (lista) => BD.craftTexto(lista);

  $('edicao-campos').addEventListener('click', (e) => {
    if (e.target.closest('[data-craft-adicionar]')) {
      const caixa = $('edicao-campos').querySelector('.editor-craft');
      adicionarLinhaCraft(caixa).querySelector('input').focus();
      return;
    }
    const remover = e.target.closest('[data-craft-remover]');
    if (remover) remover.closest('.linha-craft').remove();
  });

  function abrirEdicao(titulo, campos, salvar, opcoes = {}) {
    $('edicao-titulo').textContent = titulo;
    $('form-edicao').classList.toggle('modal-extra-largo', !!opcoes.largo);
    $('edicao-campos').innerHTML = `<div class="grade-form">${campos.map(campoHTML).join('')}</div>`;
    $('edicao-erro').hidden = true;
    aoSalvar = async () => {
      const valores = {};
      campos.filter((c) => c.tipo !== 'html' && c.tipo !== 'secao').forEach((c) => {
        const el = $(`campo-${c.nome}`);
        valores[c.nome] = c.tipo === 'craft' ? lerCraft(el) : c.tipo === 'checkbox' ? el.checked : el.value.trim();
      });
      const faltando = campos.find((c) => c.obrigatorio && valores[c.nome] === '');
      if (faltando) throw new Error(`Preencha o campo "${faltando.rotulo}".`);
      await salvar(valores);
    };
    campos.filter((c) => c.tipo === 'craft').forEach((c) => {
      const lista = (c.valor || []).length ? c.valor : [{ material: '', quantidade: 1, a_cada: 1 }];
      lista.forEach((m) => adicionarLinhaCraft($(`campo-${c.nome}`), m));
    });
    const primeiro = $('edicao-campos').querySelector('input, textarea');
    BD.abrirModal($('modal-edicao'), primeiro);
  }

  $('form-edicao').addEventListener('submit', async (e) => {
    e.preventDefault();
    const botao = $('edicao-salvar');
    botao.disabled = true;
    try {
      await aoSalvar();
      BD.fecharModal($('modal-edicao'));
      BD.toast('Salvo com sucesso.', 'ok');
    } catch (erro) {
      $('edicao-erro').textContent = BD.mensagemErro(erro);
      $('edicao-erro').hidden = false;
    } finally {
      botao.disabled = false;
    }
  });

  $('edicao-cancelar').addEventListener('click', () => BD.fecharModal($('modal-edicao')));
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !$('modal-edicao').hidden) BD.fecharModal($('modal-edicao')); });

  function falhou(resultado) {
    if (resultado.error) throw resultado.error;
    return resultado.data;
  }

  // ================================================================ vendedores

  // ---------------------------------------------------------------- pedidos de cadastro

  let solicitacoes = [];

  // Busca os pedidos pendentes e mostra o número na aba Usuários.
  async function contarSolicitacoes() {
    if (!pode('aprovar_cadastros')) return 0;
    const r = await db.from('solicitacoes_cadastro')
      .select('id, discord_id, nome, id_pagamento, mensagem, avatar, criado_em')
      .eq('status', 'pendente').order('criado_em');
    solicitacoes = r.error ? [] : r.data || [];
    const aba = document.querySelector('[data-aba="vendedores"]');
    let contador = aba.querySelector('.contador-aba');
    if (!contador) {
      contador = document.createElement('span');
      contador.className = 'contador-aba';
      aba.appendChild(contador);
    }
    contador.textContent = solicitacoes.length ? String(Math.min(solicitacoes.length, 99)) : '';
    contador.title = solicitacoes.length ? `${solicitacoes.length} pedido(s) de cadastro aguardando` : '';
    return solicitacoes.length;
  }

  async function carregarSolicitacoes() {
    const cartao = $('solicitacoes-cartao');
    if (!pode('aprovar_cadastros')) { cartao.hidden = true; return; }
    await contarSolicitacoes();
    cartao.hidden = !solicitacoes.length;
    if (!solicitacoes.length) return;
    $('solicitacoes-total').textContent = `${solicitacoes.length} aguardando`;
    $('solicitacoes-tabela').innerHTML = `<table>
      <thead><tr><th>Pessoa</th><th>ID do Discord</th><th>ID para pagamento</th><th>Mensagem</th><th>Pedido em</th><th></th></tr></thead>
      <tbody>${solicitacoes.map((s) => `
        <tr>
          <td><div class="pedido-pessoa">${s.avatar ? `<img src="${esc(s.avatar)}" alt="" loading="lazy">` : `<span class="avatar-inicial">${esc((s.nome || '?').charAt(0).toUpperCase())}</span>`}<strong>${esc(s.nome)}</strong></div></td>
          <td><code>${esc(s.discord_id)}</code></td>
          <td>${s.id_pagamento ? `<code>${esc(s.id_pagamento)}</code>` : '<span class="dica">—</span>'}</td>
          <td class="pedido-mensagem">${s.mensagem ? esc(s.mensagem) : '<span class="dica">—</span>'}</td>
          <td>${esc(BD.dataHoraBR(s.criado_em))}</td>
          <td class="acoes">
            <button type="button" class="botao-primario botao-pequeno" data-aprovar-pedido="${esc(s.id)}">✅ Aprovar</button>
            <button type="button" class="botao botao-pequeno" data-recusar-pedido="${esc(s.id)}">Recusar</button>
          </td>
        </tr>`).join('')}
      </tbody></table>`;
  }

  function aprovarPedido(s) {
    const perfis = perfisQuePossoDar(null);
    const sugerido = perfis.find((p) => semAcento(p.nome) === 'vendedor');
    abrirEdicao(`Aprovar ${s.nome}`, [
      { nome: 'nome', rotulo: 'Nome (reserva)', valor: s.nome, obrigatorio: true, max: 40, largo: true,
        dica: 'O site mostra o nome que a pessoa usa no servidor do Discord. Este nome só aparece enquanto o do Discord não for encontrado.' },
      { nome: 'id_pagamento', rotulo: 'ID para pagamento', valor: s.id_pagamento, max: 40, placeholder: 'Passaporte da cidade' },
      { nome: 'perfil_id', rotulo: 'Perfil', tipo: 'select', valor: sugerido ? sugerido.id : '', largo: true,
        opcoes: [{ valor: '', texto: '— só o perfil padrão e os cargos do Discord —' }, ...perfis.map((p) => ({ valor: p.id, texto: p.nome }))],
        dica: `ID do Discord: ${s.discord_id}. O perfil define o que a pessoa vê e faz; dá para mudar depois em Editar.` },
    ], async (val) => {
      if (val.nome.length < 2) throw new Error('O nome precisa ter pelo menos 2 letras.');
      const id = falhou(await db.rpc('aprovar_cadastro', {
        p_id: s.id, p_perfil_id: val.perfil_id || null, p_nome: val.nome, p_id_pagamento: val.id_pagamento || null,
      }));
      await carregarVendedores();
      sincronizarNomes(id, true);
    });
  }

  function recusarPedido(s) {
    abrirEdicao(`Recusar o pedido de ${s.nome}`, [
      { nome: 'motivo', rotulo: 'Motivo da recusa', tipo: 'textarea', obrigatorio: true, max: 300, largo: true,
        dica: 'A pessoa vê este motivo ao entrar no site e pode pedir de novo.' },
    ], async (val) => {
      if (val.motivo.length < 3) throw new Error('Escreva o motivo da recusa.');
      falhou(await db.rpc('recusar_cadastro', { p_id: s.id, p_motivo: val.motivo }));
      await carregarSolicitacoes();
    });
  }

  $('solicitacoes-tabela').addEventListener('click', (e) => {
    const aprovar = e.target.closest('[data-aprovar-pedido]');
    const recusar = e.target.closest('[data-recusar-pedido]');
    const id = (aprovar || recusar)?.dataset[aprovar ? 'aprovarPedido' : 'recusarPedido'];
    const s = id && solicitacoes.find((x) => x.id === id);
    if (!s) return;
    if (aprovar) aprovarPedido(s);
    else recusarPedido(s);
  });

  async function carregarVendedores() {
    const container = $('vendedores-tabela');
    await Promise.all([carregarListasBase(), carregarCargos(), carregarSolicitacoes()]);
    if (!cache.vendedores.length) {
      container.innerHTML = '<p class="vazio">Nenhum usuário cadastrado. Clique em "+ Novo usuário".</p>';
      return;
    }
    container.innerHTML = `<table>
      <thead><tr><th>Nome no Discord</th><th>ID do Discord</th><th>ID para pagamento</th><th>Perfil</th><th>Status</th><th></th></tr></thead>
      <tbody>${cache.vendedores.map((v) => `
        <tr>
          <td><strong>${esc(nomeVendedor(v))}</strong>${v.nome_discord && v.nome_discord !== v.nome ? `<div class="dica">cadastro: ${esc(v.nome)}</div>` : ''}${!v.nome_discord ? '<div class="dica">nome do servidor ainda não buscado</div>' : ''}</td>
          <td><code>${esc(v.discord_id)}</code>${v.discord_id === meuDiscordId ? ' <span class="dica">(você)</span>' : ''}</td>
          <td>${v.id_pagamento ? `<code>${esc(v.id_pagamento)}</code>` : '<span class="dica">—</span>'}</td>
          <td>${perfisDoUsuario(v)}</td>
          <td>${etiquetaAtivo(v.ativo)}${v.no_servidor === false ? ' <span class="etiqueta inativo">Fora do servidor</span>' : ''}</td>
          <td class="acoes">${pode('gerenciar_vendedores') ? `<button type="button" class="botao botao-pequeno" data-editar-vendedor="${esc(v.id)}">Editar</button>` : ''}</td>
        </tr>`).join('')}
      </tbody></table>`;
  }

  // Perfis que um perfil pode dar: o líder dá qualquer um; os outros, só perfis com permissões que eles têm.
  function perfisQuePossoDar(atualId) {
    return cache.perfis.filter((p) => (!p.padrao || p.id === atualId) && (meuPerfil.lider || p.id === atualId || (p.permissoes || []).every((x) => pode(x))));
  }

  function editarVendedor(v) {
    const novo = !v;
    const padrao = cache.perfis.find((p) => semAcento(p.nome) === 'vendedor') || cache.perfis[0];
    v = v || { ativo: true, admin: false, perfil_id: padrao ? padrao.id : '' };
    const proprio = !novo && v.discord_id === meuDiscordId;
    abrirEdicao(novo ? "Novo usuário" : `Editar ${nomeVendedor(v)}`, [
      { nome: "nome", rotulo: "Nome (reserva)", valor: v.nome, obrigatorio: true, max: 40, largo: true,
        dica: "O site mostra o nome que a pessoa usa no servidor do Discord. Este nome só aparece enquanto o do Discord não for encontrado." },
      { nome: "discord_id", rotulo: "ID do Discord", valor: v.discord_id, obrigatorio: true, max: 20, inputmode: "numeric",
        dica: "É com ele que a pessoa entra no site. Discord: Configurações → Avançado → Modo desenvolvedor; botão direito no nome → Copiar ID do usuário." },
      { nome: "id_pagamento", rotulo: "ID para pagamento", valor: v.id_pagamento, max: 40, placeholder: "Passaporte da cidade",
        dica: "Normalmente o passaporte da cidade. É onde a pessoa recebe a comissão; aparece para quem for pagar, logo acima do valor." },
      { nome: "perfil_id", rotulo: "Perfil", tipo: "select", valor: v.perfil_id || '', largo: true, desativado: proprio && !meuPerfil.lider,
        opcoes: [{ valor: '', texto: '— só o perfil padrão e os cargos do Discord —' },
          ...perfisQuePossoDar(v.perfil_id).map((p) => ({ valor: p.id, texto: p.nome }))],
        dica: proprio && !meuPerfil.lider ? "Você não pode mudar o seu próprio perfil." : "Define o que a pessoa vê e faz. Vendedor = calculadora + registrar vendas + ranking." },
      { nome: "ativo", rotulo: "Ativo (pode entrar no site)", tipo: "checkbox", valor: v.ativo },
      ...(meuPerfil.lider ? [{ nome: "admin", rotulo: "Administrador manual / líder (acessa tudo e gerencia os perfis)", tipo: "checkbox", valor: v.admin }] : []),
      // Acesso sem Discord: no cadastro novo, gera ao salvar; na edição, abre a tela do código.
      ...(novo
        ? [{ nome: "gerar_codigo", rotulo: "🔑 Gerar código de acesso ao salvar (para quem não consegue entrar com o Discord)", tipo: "checkbox", valor: false }]
        : [{ nome: "codigo", tipo: "html", html: `<div class="bloco-codigo">
            <button type="button" class="botao botao-pequeno" data-codigo-vendedor="${esc(v.id)}">🔑 Código de acesso</button>
            <p class="dica">Para quem não consegue entrar com o Discord (ex.: conta sem e-mail): gere um código e passe para a pessoa digitar na tela de login.</p></div>` }]),
    ], async (val) => {
      if (!meuPerfil.lider) val.admin = !!v.admin; // só o líder mexe nisso
      if (val.nome.length < 2) throw new Error("O nome precisa ter pelo menos 2 letras.");
      if (!/^\d{17,20}$/.test(val.discord_id)) throw new Error("ID do Discord inválido: deve ter de 17 a 20 números.");
      const id = falhou(await db.rpc("salvar_vendedor", {
        p_id: novo ? null : v.id, p_nome: val.nome, p_discord_id: val.discord_id, p_ativo: val.ativo, p_admin: val.admin,
        p_perfil_id: val.perfil_id || null, p_id_pagamento: val.id_pagamento || null,
      }));
      await carregarVendedores();
      sincronizarNomes(id, true);
      if (novo && val.gerar_codigo) {
        const salvo = cache.vendedores.find((x) => x.id === id);
        setTimeout(() => abrirCodigo(salvo || { id, nome: val.nome }, true), 50);
      }
    });
  }

  // ---------------------------------------------------------------- código de acesso (sem Discord)

  let codigoVendedor = null;

  async function abrirCodigo(v, gerarJa) {
    codigoVendedor = v;
    $('codigo-titulo').textContent = `Código de acesso · ${nomeVendedor(v)}`;
    $('codigo-gerado').hidden = true;
    $('codigo-erro').hidden = true;
    $('codigo-revogar').hidden = true;
    $('codigo-status').textContent = 'Carregando…';
    $('codigo-copiar').textContent = '📋 Copiar código';
    $('codigo-gerar').textContent = '🔑 Gerar código';
    BD.abrirModal($('modal-codigo'), $('codigo-gerar'));
    if (gerarJa) return gerarCodigo();
    atualizarInfoCodigo();
  }

  async function atualizarInfoCodigo() {
    const { data, error } = await db.rpc('codigo_acesso_info', { p_vendedor_id: codigoVendedor.id });
    if (error) {
      $('codigo-status').textContent = '';
      $('codigo-erro').textContent = BD.mensagemErro(error);
      $('codigo-erro').hidden = false;
      return;
    }
    const partes = [];
    partes.push(data.aparelhos ? `${data.aparelhos} aparelho${data.aparelhos === 1 ? '' : 's'} conectado${data.aparelhos === 1 ? '' : 's'} por código.` : 'Nenhum aparelho conectado por código.');
    if (data.codigo_expira_em && $('codigo-gerado').hidden) partes.push(`Há um código ainda não usado, válido até ${BD.dataHoraBR(data.codigo_expira_em)} (gerar outro cancela esse).`);
    $('codigo-status').textContent = partes.join(' ');
    $('codigo-revogar').hidden = !data.aparelhos && !data.codigo_expira_em;
  }

  async function gerarCodigo() {
    const botao = $('codigo-gerar');
    botao.disabled = true;
    $('codigo-erro').hidden = true;
    const { data, error } = await db.rpc('gerar_codigo_acesso', { p_vendedor_id: codigoVendedor.id });
    botao.disabled = false;
    if (error) {
      $('codigo-erro').textContent = BD.mensagemErro(error);
      $('codigo-erro').hidden = false;
      return atualizarInfoCodigo();
    }
    $('codigo-valor').textContent = data.codigo;
    $('codigo-validade').textContent = `Vale uma vez só, até ${BD.dataHoraBR(data.expira_em)}. Se a pessoa sair do site, vai precisar de um código novo.`;
    $('codigo-gerado').hidden = false;
    botao.textContent = '🔁 Gerar outro código';
    atualizarInfoCodigo();
  }

  $('codigo-gerar').addEventListener('click', gerarCodigo);
  $('codigo-copiar').addEventListener('click', (e) => {
    BD.copiar($('codigo-valor').textContent).then(() => { e.target.textContent = '✅ Código copiado!'; });
  });
  $('codigo-revogar').addEventListener('click', async () => {
    const { data, error } = await db.rpc('revogar_acessos_codigo', { p_vendedor_id: codigoVendedor.id });
    if (error) {
      $('codigo-erro').textContent = BD.mensagemErro(error);
      $('codigo-erro').hidden = false;
      return;
    }
    $('codigo-gerado').hidden = true;
    $('codigo-gerar').textContent = '🔑 Gerar código';
    BD.toast(data ? `${data} aparelho${data === 1 ? '' : 's'} desconectado${data === 1 ? '' : 's'}.` : 'Código cancelado.', 'ok');
    atualizarInfoCodigo();
  });
  $('codigo-fechar').addEventListener('click', () => BD.fecharModal($('modal-codigo')));
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !$('modal-codigo').hidden) BD.fecharModal($('modal-codigo')); });
  $('edicao-campos').addEventListener('click', (e) => {
    const botao = e.target.closest('[data-codigo-vendedor]');
    if (!botao) return;
    const v = cache.vendedores.find((x) => x.id === botao.dataset.codigoVendedor);
    if (v) abrirCodigo(v);
  });

  // Cargos do servidor (para mostrar nomes e ligar aos perfis).
  let cargosServidor = [];

  async function carregarCargos() {
    const rc = await db.from('discord_cargos').select('id, nome, cor, posicao').order('posicao', { ascending: false });
    cargosServidor = rc.data || [];
  }

  // Perfil do cadastro + perfis que vêm dos cargos do Discord.
  function perfisDoUsuario(v) {
    const doCadastro = cache.perfis.find((p) => p.id === v.perfil_id);
    const porCargo = cache.perfis.filter((p) => p.id !== v.perfil_id && (p.cargos || []).some((c) => (v.cargos || []).includes(c)));
    const partes = [];
    if (v.admin) partes.push('<span class="etiqueta parceria">👑 Líder</span>');
    if (doCadastro) partes.push(`<span class="etiqueta">${esc(doCadastro.nome)}</span>`);
    porCargo.forEach((p) => partes.push(`<span class="etiqueta">${esc(p.nome)}</span>`));
    const padrao = cache.perfis.find((p) => p.padrao);
    if (!partes.length) return padrao ? `<span class="dica">só o padrão (${esc(padrao.nome)})</span>` : '<span class="dica">sem perfil</span>';
    return partes.join(' ') + (porCargo.length ? `<div class="dica">pelo cargo: ${esc(porCargo.map((p) => p.nome).join(', '))}</div>` : '');
  }

  function nomeVendedor(v) {
    return v.nome_discord || v.nome;
  }

  const esperar = (ms) => new Promise((r) => setTimeout(r, ms));

  // Pede os nomes ao Discord (pelo banco) e aplica as respostas, que chegam em 1 ou 2 segundos.
  async function sincronizarNomes(vendedorId, silencioso) {
    const botao = $('sincronizar-nomes');
    const pedido = await db.rpc('discord_buscar_nomes', { p_vendedor_id: vendedorId || null });
    if (pedido.error) {
      if (!silencioso) BD.toast(BD.mensagemErro(pedido.error), 'erro');
      return;
    }
    botao.disabled = true;
    botao.textContent = '⏳ Buscando no Discord…';
    const total = { atualizados: 0, fora_do_servidor: 0, erro: null };
    for (let tentativa = 0; tentativa < 4; tentativa++) {
      await esperar(1500);
      const { data, error } = await db.rpc('discord_aplicar_nomes');
      if (error) { total.erro = BD.mensagemErro(error); break; }
      total.atualizados += data.atualizados;
      total.fora_do_servidor += data.fora_do_servidor;
      total.erro = data.erro || total.erro;
      if (!data.pendentes) break;
    }
    botao.disabled = false;
    botao.textContent = '🔄 Atualizar nomes do Discord';
    await carregarVendedores();
    if (total.erro) return BD.toast(total.erro, 'erro');
    if (total.fora_do_servidor) return BD.toast(`${total.atualizados} nome(s) atualizado(s). ${total.fora_do_servidor} pessoa(s) fora do servidor.`, 'erro');
    if (!silencioso || total.atualizados) BD.toast(`${total.atualizados} nome(s) atualizado(s) a partir do Discord.`, 'ok');
  }

  $('sincronizar-nomes').addEventListener('click', () => sincronizarNomes(null, false));

  $('vendedores-tabela').addEventListener('click', (e) => {
    const botao = e.target.closest('[data-editar-vendedor]');
    if (botao) editarVendedor(cache.vendedores.find((v) => v.id === botao.dataset.editarVendedor));
  });

  // ================================================================ parcerias

  const IMAGENS_PARCERIA = {
    img_localizacao: { arquivo: 'localizacao', titulo: 'Localização' },
    img_banner: { arquivo: 'tabela', titulo: 'Tabela de preços' },
    img_cores: { arquivo: 'cores', titulo: 'Cores da organização (carro / uniforme)' },
  };
  const TIPOS_IMAGEM = { 'image/png': 'png', 'image/jpeg': 'jpg', 'image/webp': 'webp', 'image/gif': 'gif' };
  const urlsAssinadas = {}; // caminho no Storage -> { url, expira }

  // Links temporários (1 h) para as imagens do bucket privado.
  async function urlsImagens(caminhos) {
    const agora = Date.now();
    const faltam = [...new Set(caminhos.filter(Boolean))].filter((c) => !urlsAssinadas[c] || urlsAssinadas[c].expira < agora);
    if (faltam.length) {
      const { data } = await db.storage.from('parcerias').createSignedUrls(faltam, 3600);
      (data || []).forEach((x) => { if (x.signedUrl && !x.error) urlsAssinadas[x.path] = { url: x.signedUrl, expira: agora + 50 * 60 * 1000 }; });
    }
    return (c) => (c && urlsAssinadas[c] ? urlsAssinadas[c].url : '');
  }

  function chipsProdutos(lista) {
    if (!(lista || []).length) return '<span class="dica">—</span>';
    return `<div class="chips">${lista.map((n) => `<span class="chip">${esc(n)}</span>`).join('')}</div>`;
  }

  // Todos os produtos já usados nas parcerias (grafia padrão), em ordem alfabética.
  function produtosConhecidos() {
    const mapa = new Map();
    cache.parcerias.forEach((p) => (p.produtos || []).forEach((n) => { const k = semAcento(n); if (!mapa.has(k)) mapa.set(k, n); }));
    return [...mapa.values()].sort((a, b) => a.localeCompare(b, 'pt-BR'));
  }

  const semAcento = (t) => String(t || '').normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase();

  function parceriasFiltradas() {
    const busca = semAcento($('parcerias-busca').value.trim());
    const produto = $('parcerias-produto').value;
    const status = $('parcerias-status').value;
    return cache.parcerias.filter((p) => {
      if (status === 'ativa' && !p.ativo) return false;
      if (status === 'encerrada' && p.ativo) return false;
      if (produto && !(p.produtos || []).some((n) => semAcento(n) === semAcento(produto))) return false;
      if (!busca) return true;
      // todas as palavras digitadas precisam aparecer (em qualquer ordem)
      const texto = semAcento(`${p.nome} ${p.responsavel || ''} ${p.feita_por_nome || ''} ${(p.produtos || []).join(' ')} ${p.observacoes || ''}`);
      return busca.split(/\s+/).every((palavra) => texto.includes(palavra));
    });
  }

  let semanaParcerias = {};

  async function carregarParcerias() {
    const container = $('parcerias-tabela');
    await carregarListasBase();
    const filtroProduto = $('parcerias-produto');
    const escolhido = filtroProduto.value;
    filtroProduto.innerHTML = '<option value="">Todos os produtos</option>'
      + produtosConhecidos().map((n) => `<option value="${esc(n)}">${esc(n)}</option>`).join('');
    filtroProduto.value = escolhido;
    if (filtroProduto.value !== escolhido) filtroProduto.value = '';
    // Total vendido por parceria na semana atual.
    const ini = BD.inicioSemana(new Date());
    const { data: sem } = await db.rpc('vendas_por_parceria', { p_inicio: BD.dataISO(ini), p_fim: BD.dataISO(BD.somarDias(ini, 6)) });
    semanaParcerias = Object.fromEntries((sem || []).map((x) => [x.parceria_id, x]));
    await renderizarParcerias();
  }

  async function renderizarParcerias() {
    const container = $('parcerias-tabela');
    $('parcerias-limpar').hidden = !$('parcerias-busca').value;
    if (!cache.parcerias.length) {
      $('parcerias-contagem').textContent = '';
      container.innerHTML = `<p class="vazio">Nenhuma parceria cadastrada.${pode('editar_parcerias') ? ' Clique em "+ Nova parceria".' : ''}</p>`;
      return;
    }
    const lista = parceriasFiltradas();
    const filtrando = $('parcerias-busca').value.trim() || $('parcerias-produto').value || $('parcerias-status').value;
    $('parcerias-contagem').textContent = filtrando
      ? `${lista.length} de ${cache.parcerias.length} parceria${cache.parcerias.length === 1 ? '' : 's'}`
      : `${cache.parcerias.length} parceria${cache.parcerias.length === 1 ? '' : 's'} · ${cache.parcerias.filter((p) => p.ativo).length} ativa${cache.parcerias.filter((p) => p.ativo).length === 1 ? '' : 's'}`;
    if (!lista.length) {
      container.innerHTML = '<p class="vazio">Nenhuma parceria encontrada com esse filtro.</p>';
      return;
    }
    container.innerHTML = `<table class="tabela-parcerias">
      <thead><tr><th>Parceria</th><th>Produtos</th><th>Feita por</th><th class="num">Semana</th><th>Status</th><th></th></tr></thead>
      <tbody>${lista.map((p) => {
        const sem = semanaParcerias[p.id];
        return `<tr class="${p.ativo ? '' : 'encerrada'}">
          <td>
            <div class="parceria-nome">
              <div><strong>${esc(p.nome)}</strong>${p.responsavel ? `<div class="dica">${esc(p.responsavel)}</div>` : ''}</div>
            </div>
          </td>
          <td>${chipsProdutos(p.produtos)}</td>
          <td>${esc(p.feita_por_nome || '—')}</td>
          <td class="num">${sem ? `${formatarValor(sem.total)}<div class="dica">${sem.quantidade} venda(s)</div>` : '—'}</td>
          <td>${p.ativo ? '<span class="etiqueta ativo">Ativa</span>' : `<span class="etiqueta inativo">Encerrada</span>${p.encerrada_em ? `<div class="dica">${esc(BD.dataBR(p.encerrada_em))}</div>` : ''}`}</td>
          <td class="acoes">
            <button type="button" class="botao-primario botao-pequeno" data-ver-parceria="${esc(p.id)}">👁️ Visualizar</button>
            ${pode('editar_parcerias') ? `<button type="button" class="botao botao-pequeno" data-editar-parceria="${esc(p.id)}">Editar</button>` : ''}
          </td>
        </tr>`;
      }).join('')}
      </tbody></table>`;
  }

  ['parcerias-busca', 'parcerias-produto', 'parcerias-status'].forEach((id) => $(id).addEventListener('input', renderizarParcerias));
  $('parcerias-limpar').addEventListener('click', () => { $('parcerias-busca').value = ''; renderizarParcerias(); $('parcerias-busca').focus(); });
  $('parcerias-busca').addEventListener('keydown', (e) => { if (e.key === 'Escape' && e.target.value) { e.stopPropagation(); e.target.value = ''; renderizarParcerias(); } });

  // ---------------------------------------------------------------- notificar alteração
  // Depois de mexer em produto ou parceria, o banco guarda o aviso como pendente e aqui a pessoa decide.
  let pendentesNotificar = [];

  async function perguntarNotificacao() {
    const { data, error } = await db.rpc('novidades_pendentes');
    if (error || !Array.isArray(data) || !data.length) return;
    pendentesNotificar = data;
    $('notificar-lista').innerHTML = data.map((n) => `
      <li class="novidade-${esc(n.tipo)}"><span class="novidade-icone" aria-hidden="true">${({ preco: '💲', produto: '📦', parceria: '🤝' })[n.tipo] || '🔔'}</span>
        <div><strong>${esc(n.titulo)}</strong>${n.descricao ? `<p>${esc(n.descricao)}</p>` : ''}</div></li>`).join('');
    $('notificar-mensagem').value = '';
    $('notificar-erro').hidden = true;
    $('notificar-sim').disabled = $('notificar-nao').disabled = false;
    BD.abrirModal($('modal-notificar'), $('notificar-sim'));
  }

  async function decidirNotificacao(notificar) {
    $('notificar-sim').disabled = $('notificar-nao').disabled = true;
    const { error } = await db.rpc('decidir_novidades', {
      p_ids: pendentesNotificar.map((n) => n.id), p_notificar: notificar, p_mensagem: $('notificar-mensagem').value.trim() || null,
    });
    if (error) {
      $('notificar-erro').textContent = BD.mensagemErro(error);
      $('notificar-erro').hidden = false;
      $('notificar-sim').disabled = $('notificar-nao').disabled = false;
      return;
    }
    BD.fecharModal($('modal-notificar'));
    if (notificar) BD.toast('Notificação enviada para todos.', 'ok');
  }

  $('notificar-sim').addEventListener('click', () => decidirNotificacao(true));
  $('notificar-nao').addEventListener('click', () => decidirNotificacao(false));
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !$('modal-notificar').hidden && !$('notificar-nao').disabled) decidirNotificacao(false); });

  // Emojis dos produtos no Discord: atualiza logo depois de mudar um produto (sem travar a tela).
  function atualizarEmojis() {
    db.rpc('emojis_atualizar').then(() => {}, () => {});
  }

  // Fórum de parceiros no Discord: atualiza logo depois de mudar uma parceria (sem travar a tela).
  function atualizarForum() {
    db.rpc('forum_atualizar').then(() => {}, () => {});
  }

  // ---------------------------------------------------------------- cadastro

  let parceriaEditando = null;
  const imagensEscolhidas = {}; // campo -> File | 'remover'

  function montarCampoImagem(el, campo, url) {
    const info = IMAGENS_PARCERIA[campo];
    const atual = parceriaEditando && parceriaEditando[campo];
    el.innerHTML = `<span class="rotulo">${el.querySelector('.rotulo').innerHTML}</span>
      <div class="previa-imagem area-colar" tabindex="0" role="button" data-colar="${campo}"
           aria-label="${esc(info.titulo)}: clique aqui e cole um print com Ctrl+V, ou arraste uma imagem">
        ${atual && url(atual) ? `<img src="${esc(url(atual))}" alt="${esc(info.titulo)}">` : '<span class="dica">📋 Clique aqui e cole o print (Ctrl+V)<br>ou arraste a imagem</span>'}
      </div>
      <input type="file" accept="image/png,image/jpeg,image/webp,image/gif" data-imagem="${campo}">
      ${atual ? `<label class="checkbox"><input type="checkbox" data-remover="${campo}"> Remover imagem</label>` : ''}`;
  }

  // Guarda a imagem escolhida (arquivo, print colado ou arrastado) e mostra a prévia.
  function aplicarImagem(campo, f) {
    if (!f) return;
    if (!TIPOS_IMAGEM[f.type]) { BD.toast('Isso não é uma imagem PNG, JPG, WEBP ou GIF.', 'erro'); return; }
    imagensEscolhidas[campo] = f;
    const area = document.querySelector(`#form-parceria [data-colar="${campo}"]`);
    try { area.innerHTML = `<img src="${URL.createObjectURL(f)}" alt="">`; } catch (e) { area.innerHTML = '<span class="dica">✅ Imagem pronta para salvar</span>'; }
    area.classList.add('nova');
    const remover = document.querySelector(`#form-parceria [data-remover="${campo}"]`);
    if (remover) remover.checked = false;
  }

  function imagemDaAreaDeTransferencia(dados) {
    const itens = [...((dados && dados.items) || [])];
    const item = itens.find((i) => i.kind === 'file' && TIPOS_IMAGEM[i.type]);
    if (item) return item.getAsFile();
    return [...((dados && dados.files) || [])].find((f) => TIPOS_IMAGEM[f.type]) || null;
  }

  let ultimaAreaImagem = null;
  $('form-parceria').addEventListener('focusin', (e) => {
    const area = e.target.closest('[data-colar]');
    if (area) ultimaAreaImagem = area.dataset.colar;
  });
  $('form-parceria').addEventListener('click', (e) => {
    const area = e.target.closest('[data-colar]');
    if (area) { area.focus(); ultimaAreaImagem = area.dataset.colar; }
  });
  // Colar (Ctrl+V): vai para o quadro selecionado; sem quadro selecionado, para o primeiro vazio.
  document.addEventListener('paste', (e) => {
    if ($('modal-parceria').hidden) return;
    const f = imagemDaAreaDeTransferencia(e.clipboardData);
    if (!f) return; // texto: deixa colar normalmente nos campos
    e.preventDefault();
    const alvo = document.activeElement && document.activeElement.closest && document.activeElement.closest('[data-colar]');
    let campo = alvo ? alvo.dataset.colar : ultimaAreaImagem;
    if (!campo) campo = Object.keys(IMAGENS_PARCERIA).find((c) => !imagensEscolhidas[c] && !(parceriaEditando && parceriaEditando[c])) || 'img_localizacao';
    aplicarImagem(campo, f);
    BD.toast(`Print colado em "${IMAGENS_PARCERIA[campo].titulo}".`, 'ok');
  });
  $('form-parceria').addEventListener('dragover', (e) => { if (e.target.closest('[data-colar]')) { e.preventDefault(); e.target.closest('[data-colar]').classList.add('arrastando'); } });
  $('form-parceria').addEventListener('dragleave', (e) => { const a = e.target.closest('[data-colar]'); if (a) a.classList.remove('arrastando'); });
  $('form-parceria').addEventListener('drop', (e) => {
    const area = e.target.closest('[data-colar]');
    if (!area) return;
    e.preventDefault();
    area.classList.remove('arrastando');
    aplicarImagem(area.dataset.colar, imagemDaAreaDeTransferencia(e.dataTransfer));
  });

  // ---------------------------------------------------------------- produtos da organização (tags)

  let produtosEscolhidos = [];

  function desenharProdutos() {
    const caixa = $('parceria-produtos');
    caixa.querySelector('.tags').innerHTML = produtosEscolhidos.map((n, i) =>
      `<span class="chip tag">${esc(n)} <button type="button" data-tirar-produto="${i}" aria-label="Remover ${esc(n)}">×</button></span>`).join('');
  }

  function sugestoesProduto() {
    const entrada = $('parceria-produto-novo');
    const termo = semAcento(entrada.value.trim());
    const ja = new Set(produtosEscolhidos.map(semAcento));
    const lista = produtosConhecidos().filter((n) => !ja.has(semAcento(n)) && (!termo || semAcento(n).includes(termo))).slice(0, 8);
    const caixa = $('parceria-produto-sugestoes');
    const existeIgual = produtosConhecidos().some((n) => semAcento(n) === termo);
    caixa.innerHTML = lista.map((n) => `<button type="button" class="sugestao" data-sugestao="${esc(n)}">${esc(n)}</button>`).join('')
      + (termo && !existeIgual ? `<button type="button" class="sugestao nova" data-sugestao="${esc(entrada.value.trim())}">+ Adicionar "${esc(entrada.value.trim())}" (novo)</button>` : '');
    caixa.hidden = !caixa.innerHTML;
  }

  function adicionarProduto(texto) {
    let n = String(texto || '').replace(/\s+/g, ' ').trim();
    if (!n) return;
    if (n.length > 40) { BD.toast('O nome do produto pode ter no máximo 40 caracteres.', 'erro'); return; }
    // Se já existe em outra parceria, usa exatamente a mesma escrita.
    const igual = produtosConhecidos().find((x) => semAcento(x) === semAcento(n));
    if (igual) n = igual;
    if (!produtosEscolhidos.some((x) => semAcento(x) === semAcento(n))) produtosEscolhidos.push(n);
    $('parceria-produto-novo').value = '';
    desenharProdutos();
    sugestoesProduto();
    $('parceria-produto-novo').focus();
  }

  async function editarParceria(p) {
    parceriaEditando = p || null;
    Object.keys(imagensEscolhidas).forEach((k) => delete imagensEscolhidas[k]);
    $('parceria-titulo').textContent = p ? `Editar ${p.nome}` : 'Nova parceria';
    $('parceria-nome').value = p ? p.nome : '';
    $('parceria-responsavel').value = (p && p.responsavel) || '';
    $('parceria-observacoes').value = (p && p.observacoes) || '';
    const meuId = (cache.vendedores.find((v) => v.discord_id === meuDiscordId) || {}).id || '';
    $('parceria-feita-por').innerHTML = '<option value="">—</option>'
      + cache.vendedores.map((v) => `<option value="${esc(v.id)}">${esc(nomeVendedor(v))}${v.ativo ? '' : ' (inativo)'}</option>`).join('');
    $('parceria-feita-por').value = p ? (p.feita_por_id || '') : meuId;
    produtosEscolhidos = [...((p && p.produtos) || [])];
    $('parceria-produtos').innerHTML = `<div class="tags"></div>
      <div class="entrada-produto">
        <input id="parceria-produto-novo" type="text" maxlength="40" autocomplete="off" placeholder="Digite o produto e aperte Enter">
        <button type="button" class="botao botao-pequeno" id="parceria-produto-adicionar">Adicionar</button>
      </div>
      <div id="parceria-produto-sugestoes" class="sugestoes" hidden></div>`;
    desenharProdutos();
    ultimaAreaImagem = null;
    const url = await urlsImagens(p ? [p.img_localizacao, p.img_banner, p.img_cores] : []);
    document.querySelectorAll('#form-parceria .campo-imagem').forEach((el) => montarCampoImagem(el, el.dataset.campo, url));
    // Encerrar / reativar: só ao editar e só para quem tem a permissão.
    const situacao = $('parceria-situacao');
    situacao.hidden = !(p && pode('encerrar_parceria'));
    situacao.innerHTML = situacao.hidden ? '' : p.ativo
      ? `<p class="dica">Encerrar tira a parceria da calculadora. O cadastro e o histórico ficam guardados.</p>
         <button type="button" class="botao-perigo botao-bloco" data-encerrar-parceria="${esc(p.id)}">⛔ Encerrar parceria</button>`
      : `<p class="perfil-encerrada">Encerrada em ${esc(p.encerrada_em ? BD.dataHoraBR(p.encerrada_em) : '—')}${p.encerrada_por ? ' por ' + esc(p.encerrada_por) : ''}.<br>Motivo: ${esc(p.encerrada_motivo || '—')}</p>
         <button type="button" class="botao botao-bloco" data-reativar-parceria="${esc(p.id)}">✅ Reativar parceria</button>`;
    $('parceria-erro').hidden = true;
    $('parceria-salvar').disabled = false;
    BD.abrirModal($('modal-parceria'), $('parceria-nome'));
  }

  $('parceria-produtos').addEventListener('input', (e) => { if (e.target.id === 'parceria-produto-novo') sugestoesProduto(); });
  $('parceria-produtos').addEventListener('focusin', (e) => { if (e.target.id === 'parceria-produto-novo') sugestoesProduto(); });
  $('parceria-produtos').addEventListener('keydown', (e) => {
    if (e.target.id !== 'parceria-produto-novo') return;
    if (e.key === 'Enter' || e.key === ',') { e.preventDefault(); adicionarProduto(e.target.value); }
    if (e.key === 'Backspace' && !e.target.value && produtosEscolhidos.length) { produtosEscolhidos.pop(); desenharProdutos(); sugestoesProduto(); }
  });
  $('parceria-produtos').addEventListener('click', (e) => {
    const sug = e.target.closest('[data-sugestao]');
    if (sug) return adicionarProduto(sug.dataset.sugestao);
    if (e.target.id === 'parceria-produto-adicionar') return adicionarProduto($('parceria-produto-novo').value);
    const tirar = e.target.closest('[data-tirar-produto]');
    if (tirar) { produtosEscolhidos.splice(Number(tirar.dataset.tirarProduto), 1); desenharProdutos(); sugestoesProduto(); }
  });

  $('form-parceria').addEventListener('change', (e) => {
    const arquivo = e.target.closest('[data-imagem]');
    if (arquivo) {
      const f = arquivo.files[0];
      if (f) aplicarImagem(arquivo.dataset.imagem, f); else delete imagensEscolhidas[arquivo.dataset.imagem];
      return;
    }
    const remover = e.target.closest('[data-remover]');
    if (remover) {
      if (remover.checked) imagensEscolhidas[remover.dataset.remover] = 'remover';
      else delete imagensEscolhidas[remover.dataset.remover];
    }
  });

  $('form-parceria').addEventListener('submit', async (e) => {
    e.preventDefault();
    const erro = $('parceria-erro');
    const botao = $('parceria-salvar');
    erro.hidden = true;
    try {
      const nome = $('parceria-nome').value.trim();
      if (!nome) throw new Error('Preencha o nome da parceria.');
      for (const [campo, f] of Object.entries(imagensEscolhidas)) {
        if (f === 'remover') continue;
        if (!TIPOS_IMAGEM[f.type]) throw new Error(`${IMAGENS_PARCERIA[campo].titulo}: use uma imagem PNG, JPG, WEBP ou GIF.`);
        if (f.size > 5 * 1024 * 1024) throw new Error(`${IMAGENS_PARCERIA[campo].titulo}: a imagem pode ter no máximo 5 MB.`);
      }
      botao.disabled = true;
      const dados = {
        nome,
        responsavel: $('parceria-responsavel').value.trim() || null,
        observacoes: $('parceria-observacoes').value.trim() || null,
        feita_por_id: $('parceria-feita-por').value || null,
        produtos: (() => { const sobra = $('parceria-produto-novo').value.trim(); if (sobra) adicionarProduto(sobra); return produtosEscolhidos.slice(); })(),
      };
      let id = parceriaEditando && parceriaEditando.id;
      if (id) falhou(await db.from('parcerias').update(dados).eq('id', id));
      else id = falhou(await db.from('parcerias').insert(dados).select('id').single()).id;

      // Imagens: envia as novas, depois grava os caminhos e apaga as antigas.
      const imagens = {};
      const apagar = [];
      for (const [campo, f] of Object.entries(imagensEscolhidas)) {
        const antiga = parceriaEditando && parceriaEditando[campo];
        if (f === 'remover') {
          imagens[campo] = null;
        } else {
          const caminho = `${id}/${IMAGENS_PARCERIA[campo].arquivo}-${Date.now()}.${TIPOS_IMAGEM[f.type]}`;
          const { error } = await db.storage.from('parcerias').upload(caminho, f, { contentType: f.type, upsert: false });
          if (error) throw new Error(`Não consegui enviar "${IMAGENS_PARCERIA[campo].titulo}": ${BD.mensagemErro(error)}`);
          imagens[campo] = caminho;
        }
        if (antiga) apagar.push(antiga);
      }
      if (Object.keys(imagens).length) falhou(await db.from('parcerias').update(imagens).eq('id', id));
      if (apagar.length) await db.storage.from('parcerias').remove(apagar);

      BD.fecharModal($('modal-parceria'));
      BD.toast('Parceria salva.', 'ok');
      atualizarForum();
      perguntarNotificacao();
      await carregarParcerias();
    } catch (err) {
      erro.textContent = BD.mensagemErro(err);
      erro.hidden = false;
      botao.disabled = false;
      if (parceriaEditando === null) carregarParcerias(); // pode ter criado antes de falhar uma imagem
    }
  });

  $('parceria-cancelar').addEventListener('click', () => BD.fecharModal($('modal-parceria')));

  // ---------------------------------------------------------------- encerrar / reativar

  let encerrando = null;

  function abrirEncerrar(p) {
    encerrando = p;
    $('encerrar-nome').textContent = p.nome;
    $('encerrar-motivo').value = '';
    $('encerrar-erro').hidden = true;
    $('encerrar-confirmar').disabled = false;
    BD.abrirModal($('modal-encerrar'), $('encerrar-motivo'));
  }

  $('form-encerrar').addEventListener('submit', async (e) => {
    e.preventDefault();
    const motivo = $('encerrar-motivo').value.trim();
    const erro = $('encerrar-erro');
    if (motivo.length < 3) {
      erro.textContent = 'Informe o motivo do encerramento.';
      erro.hidden = false;
      $('encerrar-motivo').focus();
      return;
    }
    $('encerrar-confirmar').disabled = true;
    const { error } = await db.rpc('encerrar_parceria', { p_id: encerrando.id, p_motivo: motivo });
    if (error) {
      erro.textContent = BD.mensagemErro(error);
      erro.hidden = false;
      $('encerrar-confirmar').disabled = false;
      return;
    }
    BD.fecharModal($('modal-encerrar'));
    BD.fecharModal($('modal-parceria'));
    BD.toast('Parceria encerrada.', 'ok');
    atualizarForum();
    perguntarNotificacao();
    await carregarParcerias();
    if (!$('modal-perfil').hidden) verParceria(encerrando.id);
  });

  $('encerrar-cancelar').addEventListener('click', () => BD.fecharModal($('modal-encerrar')));

  async function reativarParceria(p) {
    const { error } = await db.rpc('reativar_parceria', { p_id: p.id });
    if (!error) BD.fecharModal($('modal-parceria'));
    BD.toast(error ? BD.mensagemErro(error) : 'Parceria reativada.', error ? 'erro' : 'ok');
    if (!error) { atualizarForum(); perguntarNotificacao(); }
    await carregarParcerias();
    if (!$('modal-perfil').hidden) verParceria(p.id);
  }

  // ---------------------------------------------------------------- perfil

  const ROTULO_HISTORICO = { criada: '🤝 Criada', editada: '✏️ Editada', encerrada: '⛔ Encerrada', reativada: '✅ Reativada' };

  async function verParceria(id) {
    const p = cache.parcerias.find((x) => x.id === id);
    if (!p) return;
    const conteudo = $('perfil-conteudo');
    conteudo.innerHTML = '<p class="carregando">Carregando…</p>';
    BD.abrirModal($('modal-perfil'), $('perfil-fechar'));
    const [{ data: perfil, error }, url] = await Promise.all([
      db.rpc('perfil_parceria', { p_id: id }),
      urlsImagens([p.img_banner, p.img_localizacao, p.img_cores]),
    ]);
    if (error) {
      conteudo.innerHTML = `<p class="status erro">${esc(BD.mensagemErro(error))}</p>`;
      return;
    }
    const imagem = (campo) => (p[campo] && url(p[campo])
      ? `<button type="button" class="perfil-imagem" data-ampliar="${esc(url(p[campo]))}" data-titulo="${esc(IMAGENS_PARCERIA[campo].titulo)}">
           <img src="${esc(url(p[campo]))}" alt="${esc(IMAGENS_PARCERIA[campo].titulo)}"><span>${esc(IMAGENS_PARCERIA[campo].titulo)}</span></button>`
      : '');
    const vendas = perfil.vendas || [];
    const historico = perfil.historico || [];
    conteudo.innerHTML = `
      <div class="perfil-cabecalho perfil-cabecalho-grande">
        <h2 id="perfil-nome">${esc(p.nome)}</h2>
        ${p.ativo ? '<span class="etiqueta ativo">Ativa</span>' : '<span class="etiqueta inativo">Encerrada</span>'}
      </div>
      ${p.ativo ? '' : `<div class="perfil-encerrada"><strong>Encerrada em ${esc(p.encerrada_em ? BD.dataHoraBR(p.encerrada_em) : '—')}</strong>
        ${p.encerrada_por ? ` por ${esc(p.encerrada_por)}` : ''}<p>Motivo: ${esc(p.encerrada_motivo || '—')}</p></div>`}
      <div class="perfil-acoes">
        ${pode('editar_parcerias') ? `<button type="button" class="botao botao-pequeno" data-editar-parceria="${esc(p.id)}">✏️ Editar</button>` : ''}
        ${pode('encerrar_parceria') ? (p.ativo
          ? `<button type="button" class="botao-perigo botao-pequeno" data-encerrar-parceria="${esc(p.id)}">⛔ Encerrar</button>`
          : `<button type="button" class="botao botao-pequeno" data-reativar-parceria="${esc(p.id)}">✅ Reativar</button>`) : ''}
      </div>
      <dl class="perfil-dados">
        <div><dt>Quem fez a parceria</dt><dd>${esc(p.feita_por_nome || '—')}</dd></div>
        <div><dt>Responsável / contato</dt><dd>${esc(p.responsavel || '—')}</dd></div>
        <div><dt>Cadastrada em</dt><dd>${esc(BD.dataHoraBR(p.criado_em))}</dd></div>
        <div class="largura-total"><dt>Produtos que vendem</dt><dd>${chipsProdutos(p.produtos)}</dd></div>
        ${p.observacoes ? `<div class="largura-total"><dt>Observações</dt><dd>${esc(p.observacoes)}</dd></div>` : ''}
      </dl>
      ${imagem('img_banner') || imagem('img_localizacao') || imagem('img_cores') ? `<div class="perfil-imagens">${imagem('img_banner')}${imagem('img_localizacao')}${imagem('img_cores')}</div>` : ''}
      <div class="kpis perfil-kpis">
        <div class="kpi"><span>Total comprado</span><strong>${formatarValor(perfil.total)}</strong></div>
        <div class="kpi"><span>Vendas</span><strong>${perfil.quantidade}</strong></div>
        <div class="kpi"><span>Primeira venda</span><strong class="kpi-data">${perfil.primeira_venda ? esc(BD.dataBR(perfil.primeira_venda)) : '—'}</strong></div>
        <div class="kpi"><span>Última venda</span><strong class="kpi-data">${perfil.ultima_venda ? esc(BD.dataBR(perfil.ultima_venda)) : '—'}</strong></div>
      </div>
      ${(perfil.por_produto || []).length ? `<h3>📦 O que mais compra</h3>${chipsQuantidade(perfil.por_produto)}` : ''}
      <h3>🧾 Histórico de vendas</h3>
      ${vendas.length ? `<div class="tabela-wrap"><table>
        <thead><tr><th>#</th><th>Data</th><th>Vendedor</th><th>Itens</th><th class="num">Total</th></tr></thead>
        <tbody>${vendas.map((v) => `<tr class="${v.cancelada ? 'cancelada' : ''}">
          <td>${v.numero}</td><td>${esc(BD.dataHoraBR(v.criado_em))}</td><td>${esc(v.vendedor_nome)}</td>
          <td class="dica">${esc(v.itens || '')}</td><td class="num">${formatarValor(v.total)}${v.cancelada ? ' <span class="etiqueta inativo">cancelada</span>' : ''}</td></tr>`).join('')}
        </tbody></table></div>` : '<p class="vazio">Nenhuma venda para esta parceria ainda.</p>'}
      <h3>🕓 Histórico da parceria</h3>
      <ol class="linha-tempo">${historico.map((h) => `
        <li class="evento-${esc(h.tipo)}"><strong>${ROTULO_HISTORICO[h.tipo] || esc(h.tipo)}</strong>
          <span class="dica">${esc(BD.dataHoraBR(h.criado_em))}${h.autor ? ' · ' + esc(h.autor) : ''}</span>
          ${h.descricao ? `<p>${esc(h.descricao)}</p>` : ''}</li>`).join('') || '<li class="dica">Sem registros.</li>'}</ol>`;
  }

  function chipsQuantidade(lista) {
    return `<div class="chips">${lista.map((x) => `<span class="chip">${BD.iconeProduto(x, 'chip-img')} ${esc(x.nome)} <strong>×${Number(x.quantidade).toLocaleString('pt-BR')}</strong></span>`).join('')}</div>`;
  }

  $('perfil-fechar').addEventListener('click', () => BD.fecharModal($('modal-perfil')));

  // Ver imagem grande.
  function ampliarImagem(src, titulo) {
    $('imagem-grande').src = src;
    $('imagem-grande').alt = titulo || '';
    $('imagem-titulo').textContent = titulo || '';
    BD.abrirModal($('modal-imagem'), $('imagem-fechar'));
  }
  $('imagem-fechar').addEventListener('click', () => BD.fecharModal($('modal-imagem')));
  $('modal-imagem').addEventListener('click', (e) => { if (e.target === $('modal-imagem')) BD.fecharModal($('modal-imagem')); });

  // Botões da tabela e do perfil.
  function acoesParceria(e) {
    const alvo = e.target.closest('[data-ver-parceria],[data-editar-parceria],[data-encerrar-parceria],[data-reativar-parceria],[data-ampliar]');
    if (!alvo) return;
    if (alvo.dataset.ampliar) return ampliarImagem(alvo.dataset.ampliar, alvo.dataset.titulo);
    const id = alvo.dataset.verParceria || alvo.dataset.editarParceria || alvo.dataset.encerrarParceria || alvo.dataset.reativarParceria;
    const p = cache.parcerias.find((x) => x.id === id);
    if (!p) return;
    if (alvo.dataset.verParceria) return verParceria(id);
    if (alvo.dataset.editarParceria) { BD.fecharModal($('modal-perfil')); return editarParceria(p); }
    if (alvo.dataset.encerrarParceria) return abrirEncerrar(p);
    if (alvo.dataset.reativarParceria) return reativarParceria(p);
  }
  $('parcerias-tabela').addEventListener('click', acoesParceria);
  $('parceria-situacao').addEventListener('click', acoesParceria);
  $('perfil-conteudo').addEventListener('click', acoesParceria);

  // Esc fecha a janela de cima.
  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Escape') return;
    const topo = ['modal-imagem', 'modal-encerrar', 'modal-parceria', 'modal-perfil'].find((id) => !$(id).hidden);
    if (topo) BD.fecharModal($(topo));
  });

  // ================================================================ produtos

  async function carregarProdutos() {
    const container = $('produtos-tabela');
    await carregarListasBase();
    if (!cache.produtos.length) {
      container.innerHTML = '<p class="vazio">Nenhum produto cadastrado. Clique em "+ Novo produto".</p>';
      return;
    }
    container.innerHTML = `<table>
      <thead><tr><th>Ordem</th><th>Produto</th><th>Descrição</th><th>Categoria</th><th class="num">Parceria</th><th class="num">Pista</th><th>Craft / un.</th><th>Status</th><th></th></tr></thead>
      <tbody>${cache.produtos.map((p) => `
        <tr>
          <td>${p.ordem}</td>
          <td><span class="produto-tabela-icone">${BD.iconeProduto(p, 'produto-img-pequena')}</span> <strong>${esc(p.nome)}</strong></td>
          <td class="coluna-descricao">${p.serve_para ? esc(p.serve_para) : '<span class="dica">—</span>'}</td>
          <td>${esc(p.categoria)}</td>
          ${p.servico
            ? `<td class="num">${p.permite_parceria === false ? '<span class="dica" title="Sem preço de parceria: cobra o de pista">usa pista</span>' : formatarValor(p.preco_com_parceria)}</td>
          <td class="num">${formatarValor(p.preco_sem_parceria)}<br><span class="dica">Lavagem ${pct(p.taxa_maquina)} · Secagem ${pct(p.taxa_secagem)}<br>Cliente paga: pista ${pct(p.taxa_pista)}${p.permite_parceria === false ? '' : ` · parceria ${pct(p.taxa_parceria)}`} · membro: % da Gestão${p.minutos_por_10mil ? `<br>⏱ ${String(p.minutos_por_10mil).replace('.', ',')} min a cada 10 mil` : ''}</span></td>`
            : `<td class="num">${p.permite_parceria === false ? '<span class="dica" title="Sem preço de parceria: cobra o de pista">usa pista</span>' : formatarValor(p.preco_com_parceria)}</td>
          <td class="num">${formatarValor(p.preco_sem_parceria)}</td>`}
          <td class="dica">${esc(textoCraft(p.craft)) || '—'}</td>
          <td>${etiquetaAtivo(p.ativo)}${p.vai_fila || p.servico ? ' <span class="etiqueta pendente" title="Vai para a fila de fabricação: a venda é registrada ao concluir">🏭 Fila</span>' : ''}</td>
          <td class="acoes">${pode('gerenciar_produtos') ? `
            <button type="button" class="botao botao-pequeno" data-editar-produto="${esc(p.id)}">Editar</button>
            <button type="button" class="botao-perigo botao-pequeno" data-excluir-produto="${esc(p.id)}">Excluir</button>` : ''}
          </td>
        </tr>`).join('')}
      </tbody></table>`;
  }

  function editarProduto(p) {
    const novo = !p;
    p = p || { icone: '📦', categoria: '', craft: [], ativo: true, ordem: (cache.produtos.length + 1) * 10, botoes_quantidade: [1, 5, 10] };
    const botoesAtuais = Array.isArray(p.botoes_quantidade) ? p.botoes_quantidade : [1, 5, 10];
    abrirEdicao(novo ? 'Novo produto' : `Editar ${p.nome}`, [
      { tipo: 'secao', nome: 's1', rotulo: '🏷️ Identificação' },
      { nome: 'nome', rotulo: 'Nome', valor: p.nome, obrigatorio: true, max: 60 },
      { nome: 'categoria', rotulo: 'Categoria', valor: p.categoria, max: 30, placeholder: 'Escolha ou digite uma nova', sugestoes: categoriasConhecidas(),
        dica: 'A categoria "Serviços" vira serviço de lavagem.' },
      { nome: 'icone', rotulo: 'Ícone (emoji)', valor: p.icone, max: 8, inicioLinha: true, dica: 'No Discord e quando não há imagem.' },
      { nome: 'imagem', rotulo: 'Imagem (opcional)', valor: p.imagem, max: 300, placeholder: 'img/produtos/serra.svg ou https://…' },
      { nome: 'serve_para', rotulo: 'Descrição (serve para)', tipo: 'textarea', valor: p.serve_para, max: 300, largo: true,
        dica: 'Aparece ao passar o mouse ou tocar na imagem do produto.' },

      { tipo: 'secao', nome: 's2', rotulo: '💰 Preço e venda' },
      { nome: 'preco_sem_parceria', rotulo: 'Preço pista', tipo: 'number', min: 0, passo: 'any', valor: p.preco_sem_parceria, inicioLinha: true },
      { nome: 'preco_com_parceria', rotulo: 'Preço parceria', tipo: 'number', min: 0, passo: 'any', valor: p.preco_com_parceria },
      { nome: 'permite_parceria', rotulo: 'Tem preço de parceria', tipo: 'checkbox', valor: p.permite_parceria !== false,
        dica: 'Desmarcado: cobra o preço de pista mesmo numa venda de parceria.' },
      { nome: 'vai_fila', rotulo: '🏭 Vai para a fila de fabricação', tipo: 'checkbox', valor: !!(p.vai_fila || p.servico),
        dica: 'Entra na fila pela calculadora e a venda é registrada ao concluir. Não se vende junto com os outros produtos. Serviço sempre vai.' },
      { nome: 'ativo', rotulo: 'Ativo (aparece na calculadora)', tipo: 'checkbox', valor: p.ativo },

      { tipo: 'secao', nome: 's3', id: 'secao-servico', rotulo: '🫧 Serviço de lavagem',
        dica: 'Os preços acima são os valores brutos por unidade (para lavar dinheiro, use 1). Bruto − lavagem − secagem = limpo; o cliente recebe o bruto − a taxa cobrada e o painel fica com o resto (a base da venda e da comissão).' },
      { nome: 'taxa_maquina', rotulo: 'Lavagem (%)', tipo: 'number', min: 0, passo: 'any', valor: p.taxa_maquina, inicioLinha: true, dica: 'Só sem máquinas na Gestão (lá cada máquina tem o seu %). Ex.: 10.' },
      { nome: 'taxa_secagem', rotulo: 'Secagem (%)', tipo: 'number', min: 0, passo: 'any', valor: p.taxa_secagem ?? 0, dica: 'Sobre o molhado. 0 se não houver.' },
      { nome: 'minutos_por_10mil', rotulo: 'Minutos a cada 10.000', tipo: 'number', min: 0, passo: 'any', valor: p.minutos_por_10mil, dica: 'Só sem máquinas na Gestão (lá cada máquina tem a sua velocidade).' },
      { nome: 'taxa_pista', rotulo: 'Taxa do cliente — pista (%)', tipo: 'number', min: 0, passo: 'any', valor: p.taxa_pista, inicioLinha: true, dica: 'Ex.: 35.' },
      { nome: 'taxa_parceria', rotulo: 'Taxa do cliente — parceria (%)', tipo: 'number', min: 0, passo: 'any', valor: p.taxa_parceria, dica: 'Ex.: 30.' },

      { tipo: 'secao', nome: 's4', rotulo: '🔧 Craft (materiais usados)',
        dica: 'Quanto de cada material é gasto a cada quantas unidades do produto. Ex.: 10 Fio a cada 1 (por unidade); 0,27 Filamento a cada 1 (27% de uma carga); 1 Alvejante a cada 10.000 (de Dinheiro Sujo). Quantidade inteira arredonda para cima em unidades; decimal soma as frações (2 casas). Entra no craft do relatório e da previsão.' },
      { nome: 'craft', rotulo: '', tipo: 'craft', valor: p.craft, sugestoes: materiaisConhecidos() },

      { tipo: 'secao', nome: 's5', rotulo: '🧮 Na calculadora' },
      { nome: 'mostrar_botoes', rotulo: 'Mostrar botões de quantidade', tipo: 'checkbox', valor: botoesAtuais.length > 0,
        dica: 'Desmarcado: o vendedor só digita a quantidade.' },
      { nome: 'botoes_quantidade', rotulo: 'Botões de quantidade', valor: (botoesAtuais.length ? botoesAtuais : [1, 5, 10]).join(', '), max: 40, placeholder: '1, 5, 10', inputmode: 'numeric',
        inicioLinha: true, dica: 'Até 4 valores. Cada um vira − e +.' },
      { nome: 'ordem', rotulo: 'Ordem na lista', tipo: 'number', valor: p.ordem, dica: 'Menor aparece primeiro.' },
    ], async (val) => {
      // categoria existente: mesma escrita
      const categoria = val.categoria.replace(/\s+/g, ' ').trim();
      const catIgual = categoriasConhecidas().find((x) => semAcento(x) === semAcento(categoria));
      const servico = categoriaServico(categoria);
      let com = 0, sem = 0, maquina = null, secagem = null, taxaPista = null, taxaParceria = null, minutos = null;
      if (!val.permite_parceria) val.preco_com_parceria = '0';
      if (val.preco_sem_parceria === '' || val.preco_com_parceria === '') throw new Error(servico ? 'Preencha o preço bruto pista e o preço bruto parceria.' : 'Preencha o preço pista e o preço parceria.');
      com = Number(val.preco_com_parceria);
      sem = Number(val.preco_sem_parceria);
      if (!(com >= 0) || !(sem >= 0)) throw new Error('Os preços devem ser números maiores ou iguais a zero.');
      if (servico) {
        if (!(sem > 0) || (val.permite_parceria && !(com > 0))) throw new Error('Os preços brutos do serviço devem ser maiores que zero.');
        if (val.taxa_maquina === '' || val.taxa_pista === '' || (val.permite_parceria && val.taxa_parceria === '')) {
          throw new Error('Informe a taxa da lavagem e a taxa cobrada do cliente' + (val.permite_parceria ? ' (pista e parceria).' : ' (pista).'));
        }
        maquina = Number(val.taxa_maquina);
        secagem = val.taxa_secagem === '' ? 0 : Number(val.taxa_secagem);
        taxaPista = Number(val.taxa_pista);
        taxaParceria = val.permite_parceria ? Number(val.taxa_parceria) : null;
        minutos = val.minutos_por_10mil === '' ? null : Number(val.minutos_por_10mil);
        if (!(maquina >= 0 && maquina < 100) || !(secagem >= 0 && secagem < 100)) throw new Error('As taxas da lavagem e da secagem devem ser de 0 a menos de 100.');
        if ([taxaPista, taxaParceria ?? taxaPista].some((t) => !(t > 0 && t <= 100))) throw new Error('A taxa cobrada do cliente deve ser maior que 0 e até 100.');
        if (minutos != null && !(minutos > 0)) throw new Error('O tempo a cada 10.000 deve ser maior que zero (ou deixe vazio).');
        const custo = 100 - (100 - maquina) * (100 - secagem) / 100;
        if (Math.min(taxaPista, taxaParceria ?? taxaPista) < custo - 1e-9) {
          throw new Error(`A taxa cobrada do cliente precisa ser de pelo menos ${pct(Math.round(custo * 100) / 100)} (o custo da lavagem + secagem).`);
        }
      }
      let botoes = [];
      if (val.mostrar_botoes) {
        const partes = val.botoes_quantidade.split(/[\s,;]+/).filter(Boolean);
        botoes = partes.map((t) => Number(t.replace(/\./g, '')));
        if (!botoes.length) throw new Error('Informe ao menos um valor nos botões de quantidade, ou desmarque "Mostrar botões".');
        if (botoes.some((n) => !Number.isInteger(n) || n < 1 || n > 1000000)) throw new Error('Os botões de quantidade devem ser números inteiros de 1 a 1.000.000.');
        botoes = [...new Set(botoes)].sort((a, b) => a - b);
        if (botoes.length > 4) throw new Error('Use no máximo 4 valores nos botões de quantidade.');
      }
      const dados = {
        icone: val.icone || '📦', imagem: val.imagem || null, nome: val.nome, categoria: catIgual || categoria || 'Geral',
        preco_com_parceria: com, preco_sem_parceria: sem,
        taxa_maquina: maquina, taxa_secagem: secagem, taxa_pista: taxaPista, taxa_parceria: taxaParceria, minutos_por_10mil: minutos,
        permite_parceria: val.permite_parceria,
        vai_fila: servico || !!val.vai_fila,
        botoes_quantidade: botoes,
        craft: val.craft,
        serve_para: val.serve_para || null,
        ordem: parseInt(val.ordem, 10) || 0, ativo: val.ativo,
      };
      falhou(novo ? await db.from('produtos').insert(dados) : await db.from('produtos').update(dados).eq('id', p.id));
      carregarProdutos();
      atualizarEmojis();
      setTimeout(perguntarNotificacao, 0); // depois que o formulário fecha
    }, { largo: true });
    // Serviço mostra os percentuais; os outros produtos mostram preços e craft.
    const bloco = (n) => $(`campo-${n}`)?.closest('.grade-form > *');
    const infoServico = $('secao-servico');
    const ajustarServico = () => {
      const servico = categoriaServico($('campo-categoria').value);
      // Serviço: os preços viram "Preço bruto" e os percentuais aparecem na linha de baixo.
      $('campo-preco_sem_parceria').previousElementSibling.textContent = servico ? 'Preço bruto pista' : 'Preço pista';
      $('campo-preco_com_parceria').previousElementSibling.textContent = servico ? 'Preço bruto parceria' : 'Preço parceria';
      ['taxa_maquina', 'taxa_secagem', 'minutos_por_10mil', 'taxa_pista', 'taxa_parceria'].forEach((n) => { bloco(n).hidden = !servico; });
      if (infoServico) infoServico.hidden = !servico;
      // Serviço (lavagem) sempre vai para a fila.
      $('campo-vai_fila').disabled = servico;
      if (servico) $('campo-vai_fila').checked = true;
    };
    $('campo-categoria').addEventListener('input', ajustarServico);
    ajustarServico();
    // Sem preço de parceria: o campo fica bloqueado e zerado (volta o valor anterior ao marcar de novo).
    const precoParceria = $('campo-preco_com_parceria');
    let parceriaAnterior = precoParceria.value;
    const ajustarParceria = () => {
      const permite = $('campo-permite_parceria').checked;
      if (!permite && !precoParceria.disabled) parceriaAnterior = precoParceria.value;
      precoParceria.disabled = !permite;
      $('campo-taxa_parceria').disabled = !permite;
      precoParceria.value = permite ? (precoParceria.value === '0' && parceriaAnterior !== '0' ? parceriaAnterior : precoParceria.value) : '0';
    };
    $('campo-permite_parceria').addEventListener('change', ajustarParceria);
    ajustarParceria();
    // Sem botões de quantidade: a lista fica bloqueada (guarda o que estava escrito para quando marcar de novo).
    const ajustarBotoes = () => { $('campo-botoes_quantidade').disabled = !$('campo-mostrar_botoes').checked; };
    $('campo-mostrar_botoes').addEventListener('change', ajustarBotoes);
    ajustarBotoes();
  }

  $('produtos-tabela').addEventListener('click', async (e) => {
    const editar = e.target.closest('[data-editar-produto]');
    if (editar) return editarProduto(cache.produtos.find((p) => p.id === editar.dataset.editarProduto));
    const excluir = e.target.closest('[data-excluir-produto]');
    if (!excluir) return;
    const p = cache.produtos.find((x) => x.id === excluir.dataset.excluirProduto);
    if (!confirm(`Excluir o produto "${p.nome}"? As vendas antigas continuam com o nome registrado. Para só esconder, use "Editar" e desmarque "Ativo".`)) return;
    const { error } = await db.from('produtos').delete().eq('id', p.id);
    BD.toast(error ? BD.mensagemErro(error) : 'Produto excluído.', error ? 'erro' : 'ok');
    carregarProdutos();
    if (!error) { atualizarEmojis(); perguntarNotificacao(); }
  });

  document.querySelectorAll('[data-novo]').forEach((b) => b.addEventListener('click', () => {
    ({ vendedor: editarVendedor, parceria: editarParceria, produto: editarProduto })[b.dataset.novo]();
  }));

  // ================================================================ gestão: perfis (só o líder altera)

  let perfisOriginais = [];
  let novoPerfilSeq = 0;

  function corCargo(c) {
    return c.cor ? '#' + c.cor.toString(16).padStart(6, '0') : 'var(--texto-suave)';
  }

  function cartaoPerfil(p) {
    const usuarios = cache.vendedores.filter((v) => v.perfil_id === p.id).length;
    const marcadas = new Set(p.permissoes || []);
    const cargos = new Set(p.cargos || []);
    return `<fieldset class="perfil-card" data-perfil="${esc(p.id)}">
      <div class="perfil-topo">
        <input class="perfil-nome" type="text" maxlength="40" value="${esc(p.nome || '')}" placeholder="Nome do perfil" aria-label="Nome do perfil">
        ${p.padrao
          ? '<span class="chip">⭐ Padrão · vale para todos os usuários cadastrados</span>'
          : `<span class="dica">${usuarios} usuário${usuarios === 1 ? '' : 's'}</span>
        <button type="button" class="botao-perigo botao-pequeno" data-remover-perfil aria-label="Excluir perfil">Excluir</button>`}
      </div>${p.padrao ? '<p class="dica">Todo usuário cadastrado recebe este perfil, além do perfil do cadastro e dos cargos. Ele não pode ser excluído; para não dar nada a todos, desmarque as permissões.</p>' : ''}
      <div class="perfil-grupos">${PERMISSOES.map((g) => `
        <div class="perfil-grupo">
          <strong>${esc(g.grupo)}</strong>${g.dica ? `<span class="dica">${esc(g.dica)}</span>` : ''}
          ${g.itens.map((i) => `<label class="checkbox"><input type="checkbox" data-permissao="${i.id}" ${marcadas.has(i.id) ? 'checked' : ''}> ${esc(i.nome)}</label>`).join('')}
        </div>`).join('')}
      </div>
      <details class="perfil-cargos" ${cargos.size ? 'open' : ''} ${p.padrao ? 'hidden' : ''}>
        <summary>Cargos do Discord que dão este perfil <span class="dica">(${cargos.size} marcado${cargos.size === 1 ? '' : 's'})</span></summary>
        ${cargosServidor.length ? `<div class="lista-cargos">${cargosServidor.map((c) => `
          <label class="checkbox cargo-opcao"><input type="checkbox" data-cargo="${esc(c.id)}" ${cargos.has(c.id) ? 'checked' : ''}>
            <span class="cargo-cor" style="background:${corCargo(c)}"></span> ${esc(c.nome)}</label>`).join('')}</div>`
          : '<p class="dica">Nenhum cargo carregado. Clique em "Carregar cargos do servidor".</p>'}
      </details>
    </fieldset>`;
  }

  // ---------------------------------------------------------------- máquinas (cada uma com os seus upgrades)
  let maquinasOriginais = [];
  let novaMaquinaSeq = 0;
  const numBR = (n) => (n == null || n === '' ? '' : Number(n).toLocaleString('pt-BR', { maximumFractionDigits: 2 }));

  // Velocidade da lavagem na tela em mm:ss (ex.: 00:42 a cada 10.000); no banco, em minutos (0,70).
  const minParaMMSS = (min) => {
    if (min == null || min === '') return '';
    const s = Math.round(Number(min) * 60);
    return `${String(Math.floor(s / 60)).padStart(2, '0')}:${String(s % 60).padStart(2, '0')}`;
  };
  const mmssParaMin = (texto) => {
    const p = /^(\d{1,3}):([0-5]\d)$/.exec(String(texto).trim());
    return p ? Math.round((Number(p[1]) * 60 + Number(p[2])) / 60 * 100) / 100 : null;
  };
  // Só os dígitos contam, e os dois últimos são os segundos: digitar 42 vira 00:42; 130 vira 01:30.
  const mascaraMMSS = (texto) => {
    const d = texto.replace(/\D/g, '').replace(/^0+/, '').slice(0, 5);
    return d ? `${d.slice(0, -2).padStart(2, '0')}:${d.slice(-2).padStart(2, '0')}` : '';
  };

  // Categorias dos produtos ativos ou da fila (menos serviços) + as que já têm melhoria gravada.
  function categoriasImpressora() {
    const nomes = cache.produtos.filter((p) => (p.ativo || p.vai_fila) && !p.servico).map((p) => p.categoria)
      .concat(maquinasOriginais.flatMap((m) => Object.keys(m.melhorias || {})));
    return [...new Set(nomes)].sort((a, b) => a.localeCompare(b, 'pt-BR'));
  }
  // Uma linha por categoria: vazio = usa o padrão da impressora.
  function melhoriasImpressora(m) {
    const cats = categoriasImpressora();
    if (!cats.length) return '';
    return `<div class="maquina-melhorias"><span class="rotulo">⬆️ Melhorias por tipo de item (vazio = padrão da impressora)</span>
      ${cats.map((c) => {
    const v = (m.melhorias || {})[c] || {};
    return `<div class="maquina-melhoria" data-categoria="${esc(c)}"><strong>${esc(c)}</strong>
        <label>⏱ Segundos por rodada <input class="mel-tempo" type="number" min="1" step="1" value="${esc(v.tempo ?? '')}" placeholder="padrão"></label>
        <label>📦 Itens por rodada <input class="mel-capacidade" type="number" min="1" step="1" value="${esc(v.capacidade ?? '')}" placeholder="padrão"></label></div>`;
  }).join('')}</div>`;
  }

  function linhaMaquina(m) {
    const lav = m.tipo === 'lavagem';
    return `<div class="maquina-linha" data-maquina="${esc(m.id)}" data-tipo="${esc(m.tipo)}">
      <div class="maquina-nome"><label class="rotulo">Nome</label><input class="maq-nome" type="text" maxlength="40" value="${esc(m.nome || '')}" placeholder="${lav ? 'Ex.: Máquina 1' : 'Ex.: Impressora 1'}"></div>
      <div><label class="rotulo">⏱ ${lav ? 'Tempo a cada 10.000 (min:seg)' : 'Segundos por rodada (padrão)'}</label>
        ${lav ? `<input class="maq-tempo" type="text" inputmode="numeric" maxlength="7" value="${esc(minParaMMSS(m.tempo))}" placeholder="00:42">`
    : `<input class="maq-tempo" type="number" min="1" step="1" value="${esc(m.tempo ?? '')}">`}</div>
      ${lav ? `<div><label class="rotulo">💸 Lavagem (%)</label><input class="maq-taxa" type="number" min="0" max="99.99" step="any" value="${esc(m.taxa ?? '')}"></div>` : ''}
      <div><label class="rotulo">📦 ${lav ? 'Quantia por vez' : 'Itens por rodada (padrão)'}</label>
        <input class="maq-capacidade" type="text" inputmode="numeric" maxlength="22" value="${esc(numBR(m.capacidade))}" placeholder="${lav ? 'sem limite' : 'Ex.: 5'}"></div>
      <label class="checkbox maquina-ativa"><input class="maq-ativo" type="checkbox" ${m.ativo !== false ? 'checked' : ''}> Ativa</label>
      <button type="button" class="botao-perigo botao-pequeno" data-remover-maquina aria-label="Remover">✕</button>
      ${lav ? '' : melhoriasImpressora(m)}
    </div>`;
  }

  function desenharMaquinas() {
    ['lavagem', 'impressora'].forEach((tipo) => {
      const lista = maquinasOriginais.filter((m) => m.tipo === tipo);
      $(`maquinas-${tipo}`).innerHTML = lista.length ? lista.map(linhaMaquina).join('')
        : `<p class="vazio">Nenhuma ${tipo === 'lavagem' ? 'máquina' : 'impressora'} cadastrada. Clique em "+ ${tipo === 'lavagem' ? 'Máquina' : 'Impressora'}".</p>`;
    });
  }

  async function carregarMaquinas() {
    const { data, error } = await db.from('maquinas').select('*').order('ordem').order('nome');
    if (error) {
      ['lavagem', 'impressora'].forEach((t) => erroNaTabela($(`maquinas-${t}`), error));
      return;
    }
    maquinasOriginais = data || [];
    desenharMaquinas();
  }

  document.querySelectorAll('[data-nova-maquina]').forEach((b) => b.addEventListener('click', () => {
    const tipo = b.dataset.novaMaquina;
    const el = $(`maquinas-${tipo}`);
    if (el.querySelector('.vazio')) el.innerHTML = '';
    const n = el.querySelectorAll('[data-maquina]').length + 1;
    const anterior = [...el.querySelectorAll('[data-maquina]')].pop();
    const base = anterior ? lerMaquina(anterior) : {};
    el.insertAdjacentHTML('beforeend', linhaMaquina({
      id: `nova-${++novaMaquinaSeq}`, tipo, nome: `${tipo === 'lavagem' ? 'Máquina' : 'Impressora'} ${n}`,
      tempo: base.tempo ?? (tipo === 'lavagem' ? 0.7 : 5), taxa: base.taxa ?? 10, capacidade: base.capacidade ?? (tipo === 'lavagem' ? null : 5), melhorias: base.melhorias,
    }));
    el.lastElementChild.querySelector('.maq-nome').focus();
  }));
  ['lavagem', 'impressora'].forEach((tipo) => $(`maquinas-${tipo}`).addEventListener('click', (e) => {
    const b = e.target.closest('[data-remover-maquina]');
    if (b) b.closest('[data-maquina]').remove();
  }));

  $('maquinas-lavagem').addEventListener('input', (e) => {
    if (e.target.matches('.maq-tempo')) e.target.value = mascaraMMSS(e.target.value);
  });

  function lerMaquina(linha) {
    const lav = linha.dataset.tipo === 'lavagem';
    const tempo = linha.querySelector('.maq-tempo').value;
    const melhorias = {};
    linha.querySelectorAll('.maquina-melhoria').forEach((d) => {
      const v = {};
      [['tempo', '.mel-tempo'], ['capacidade', '.mel-capacidade']].forEach(([campo, sel]) => {
        const i = d.querySelector(sel);
        if (i.value !== '' || i.validity.badInput) v[campo] = i.validity.badInput ? NaN : Number(i.value);
      });
      if (Object.keys(v).length) melhorias[d.dataset.categoria] = v;
    });
    const cap = linha.querySelector('.maq-capacidade').value.trim();
    return {
      id: linha.dataset.maquina,
      tipo: linha.dataset.tipo,
      nome: linha.querySelector('.maq-nome').value.replace(/\s+/g, ' ').trim(),
      tempo: lav ? mmssParaMin(tempo) : (tempo === '' ? null : Number(tempo)),
      taxa: lav ? (linha.querySelector('.maq-taxa').value === '' ? null : Number(linha.querySelector('.maq-taxa').value)) : null,
      capacidade: cap ? lerValorBR(cap) : null,
      ativo: linha.querySelector('.maq-ativo').checked,
      melhorias,
    };
  }

  // Confere e devolve as máquinas da tela (com a ordem), ou lança o erro.
  function lerMaquinas() {
    return ['lavagem', 'impressora'].flatMap((tipo) => [...$(`maquinas-${tipo}`).querySelectorAll('[data-maquina]')].map((linha, i) => {
      const m = { ...lerMaquina(linha), ordem: (i + 1) * 10 };
      const lav = tipo === 'lavagem';
      const quem = m.nome || (lav ? 'máquina sem nome' : 'impressora sem nome');
      if (!m.nome) throw new Error(`Dê um nome a cada ${lav ? 'máquina de lavagem' : 'impressora'}.`);
      if (!(m.tempo > 0)) throw new Error(`${quem}: informe ${lav ? 'o tempo a cada 10.000 em minutos:segundos (ex.: 00:42)' : 'os segundos por rodada (maior que zero)'}.`);
      if (!lav && !Number.isInteger(m.tempo)) throw new Error(`${quem}: os segundos por rodada devem ser inteiros.`);
      if (lav && !(m.taxa >= 0 && m.taxa < 100)) throw new Error(`${quem}: o percentual da lavagem deve ser de 0 a menos de 100.`);
      if (lav && m.capacidade != null && !(m.capacidade > 0)) throw new Error(`${quem}: quantia por vez inválida (ex.: 500.000, ou vazio para sem limite).`);
      if (!lav && !(Number.isInteger(m.capacidade) && m.capacidade >= 1)) throw new Error(`${quem}: informe os itens por rodada (número inteiro).`);
      Object.entries(m.melhorias).forEach(([c, v]) => {
        if (Object.values(v).some((n) => !(Number.isInteger(n) && n >= 1 && n < 1e7))) throw new Error(`${quem}, ${c}: use números inteiros maiores que zero (ou vazio para o padrão).`);
      });
      return m;
    }));
  }

  // Compara as melhorias sem depender da ordem das chaves (o banco as reordena).
  const chaveMelhorias = (mel) => JSON.stringify(Object.keys(mel || {}).sort().map((c) => [c, mel[c].tempo ?? null, mel[c].capacidade ?? null]));

  async function salvarMaquinas(lista) {
    const ficam = new Set(lista.map((m) => m.id));
    for (const m of maquinasOriginais.filter((o) => !ficam.has(o.id))) falhou(await db.from('maquinas').delete().eq('id', m.id));
    for (const m of lista) {
      const dados = { tipo: m.tipo, nome: m.nome, tempo: m.tempo, taxa: m.taxa, capacidade: m.capacidade, ativo: m.ativo, ordem: m.ordem, melhorias: m.melhorias };
      if (m.id.startsWith('nova-')) { falhou(await db.from('maquinas').insert(dados)); continue; }
      const o = maquinasOriginais.find((x) => x.id === m.id);
      const igual = o && o.nome === m.nome && Number(o.tempo) === m.tempo && (o.taxa == null ? null : Number(o.taxa)) === m.taxa
        && (o.capacidade == null ? null : Number(o.capacidade)) === m.capacidade && o.ativo === m.ativo && o.ordem === m.ordem
        && chaveMelhorias(o.melhorias) === chaveMelhorias(m.melhorias);
      if (!igual) falhou(await db.from('maquinas').update(dados).eq('id', m.id));
    }
  }

  // ---------------------------------------------------------------- produtos da facção para os P1 (Bonificação semanal)
  let p1ItensOriginais = [];

  const linhaP1Item = (x) => `<div class="linha-item linha-p1-item" data-p1-item="${esc(x.id || '')}">
    <input type="text" class="item-nome" maxlength="60" placeholder="Produto (ex.: C4)" value="${esc(x.nome || '')}" autocomplete="off" aria-label="Produto">
    <input type="text" class="p1-item-preco campo-valor" inputmode="numeric" maxlength="18" placeholder="Valor" value="${esc(numBR(x.preco))}" autocomplete="off" aria-label="Valor por unidade">
    <label class="checkbox"><input type="checkbox" class="p1-item-ativo" ${x.ativo === false ? '' : 'checked'}> Ativo</label>
    <button type="button" class="botao-perigo botao-pequeno" data-remover-p1-item aria-label="Remover produto">×</button></div>`;

  async function carregarP1Itens() {
    const { data, error } = await db.from('p1_itens').select('*').order('ordem').order('nome');
    if (error) return erroNaTabela($('p1-itens'), error);
    p1ItensOriginais = data || [];
    $('p1-itens').innerHTML = p1ItensOriginais.map(linhaP1Item).join('');
  }
  $('p1-item-novo').addEventListener('click', () => {
    $('p1-itens').insertAdjacentHTML('beforeend', linhaP1Item({}));
    $('p1-itens').lastElementChild.querySelector('.item-nome').focus();
  });
  $('p1-itens').addEventListener('click', (e) => {
    const b = e.target.closest('[data-remover-p1-item]');
    if (b) b.closest('[data-p1-item]').remove();
  });

  function lerP1Itens() {
    const lista = [];
    document.querySelectorAll('#p1-itens [data-p1-item]').forEach((l) => {
      const nome = l.querySelector('.item-nome').value.replace(/\s+/g, ' ').trim();
      const texto = l.querySelector('.p1-item-preco').value.trim();
      if (!nome && !texto && !l.dataset.p1Item) return; // linha nova em branco
      if (nome.length < 2) throw new Error('Dê um nome (2 letras ou mais) a cada produto dos P1.');
      const preco = Math.round(lerValorBR(texto));
      if (!(preco > 0)) throw new Error(`Informe o valor de "${nome}".`);
      if (lista.some((x) => x.nome.toLowerCase() === nome.toLowerCase())) throw new Error(`O produto "${nome}" está repetido.`);
      lista.push({ id: l.dataset.p1Item, nome, preco, ativo: l.querySelector('.p1-item-ativo').checked, ordem: (lista.length + 1) * 10 });
    });
    return lista;
  }

  async function salvarP1Itens(lista) {
    const ficam = new Set(lista.map((x) => x.id));
    for (const o of p1ItensOriginais.filter((x) => !ficam.has(x.id))) falhou(await db.from('p1_itens').delete().eq('id', o.id));
    for (const { id, ...dados } of lista) {
      const o = p1ItensOriginais.find((x) => x.id === id);
      if (!o) falhou(await db.from('p1_itens').insert(dados));
      else if (o.nome !== dados.nome || Number(o.preco) !== dados.preco || o.ativo !== dados.ativo || o.ordem !== dados.ordem) {
        falhou(await db.from('p1_itens').update(dados).eq('id', id));
      }
    }
  }

  async function carregarGestao() {
    const el = $('perfis-lista');
    el.innerHTML = '<p class="carregando">Carregando…</p>';
    await Promise.all([carregarCargos(), carregarListasBase(), carregarP1Itens()]);
    await carregarMaquinas(); // depois dos produtos: as melhorias são por categoria
    mostrarMinimoMembro();
    perfisOriginais = JSON.parse(JSON.stringify(cache.perfis));
    el.innerHTML = cache.perfis.length ? cache.perfis.map(cartaoPerfil).join('') : '<p class="vazio">Nenhum perfil ainda. Clique em "+ Novo perfil".</p>';
    // Quem só vê a gestão (sem ser líder) não altera nada.
    const leitura = !meuPerfil.lider;
    $('gestao-somente-leitura').hidden = !leitura;
    $('aba-gestao').querySelectorAll('input, select, textarea').forEach((i) => { if (!i.closest('#form-notificacao')) i.disabled = leitura; });
    prepararNotificacao();
    ['permissoes-salvar', 'p1-item-novo', 'perfil-novo', 'cfg-carregar-cargos', 'cfg-simulado'].forEach((id) => { $(id).hidden = leitura; });
    document.querySelectorAll('[data-nova-maquina], [data-remover-maquina], [data-remover-p1-item]').forEach((b) => { b.hidden = leitura; });
    el.querySelectorAll('[data-remover-perfil]').forEach((btn) => { btn.hidden = leitura; });
    el.querySelectorAll('[data-perfil]').forEach((card) => aplicarRequisitos(card, leitura));
  }

  // ---------------------------------------------------------------- enviar notificação (geral, cargo ou usuário)
  function prepararNotificacao() {
    const form = $('form-notificacao');
    form.hidden = !pode('enviar_notificacoes');
    if (form.hidden) return;
    const cargo = $('notif-cargo').value;
    const usuario = $('notif-usuario').value;
    $('notif-cargo').innerHTML = cargosServidor.length
      ? cargosServidor.map((c) => `<option value="${esc(c.id)}">${esc(c.nome)}</option>`).join('')
      : '<option value="">Nenhum cargo carregado</option>';
    $('notif-usuario').innerHTML = cache.vendedores.filter((v) => v.ativo)
      .map((v) => ({ id: v.id, nome: v.nome_discord || v.nome }))
      .sort((a, b) => a.nome.localeCompare(b.nome, 'pt-BR'))
      .map((v) => `<option value="${esc(v.id)}">${esc(v.nome)}</option>`).join('');
    if (cargo) $('notif-cargo').value = cargo;
    if (usuario) $('notif-usuario').value = usuario;
    mostrarAlvoNotificacao();
  }

  function mostrarAlvoNotificacao() {
    const alvo = $('notif-alvo').value;
    $('notif-cargo-campo').hidden = alvo !== 'cargo';
    $('notif-usuario-campo').hidden = alvo !== 'usuario';
  }
  $('notif-alvo').addEventListener('change', mostrarAlvoNotificacao);

  $('form-notificacao').addEventListener('submit', async (e) => {
    e.preventDefault();
    const erro = $('notif-erro');
    const falha = (msg) => { erro.textContent = msg; erro.hidden = false; };
    erro.hidden = true;
    const alvo = $('notif-alvo').value;
    const destino = alvo === 'cargo' ? $('notif-cargo').value : alvo === 'usuario' ? $('notif-usuario').value : null;
    const titulo = $('notif-titulo').value.trim();
    if (titulo.length < 3) { $('notif-titulo').focus(); return falha('Escreva um título (3 letras ou mais).'); }
    if (alvo !== 'todos' && !destino) return falha(alvo === 'cargo' ? 'Escolha um cargo (carregue os cargos do servidor).' : 'Escolha um usuário.');
    const opcao = (sel) => sel.options[sel.selectedIndex] ? sel.options[sel.selectedIndex].textContent : '';
    const para = alvo === 'todos' ? 'todos os usuários' : alvo === 'cargo' ? `quem tem o cargo "${opcao($('notif-cargo'))}"` : opcao($('notif-usuario'));
    if (!confirm(`Enviar a notificação "${titulo}" para ${para}?`)) return;
    $('notif-enviar').disabled = true;
    const { data, error } = await db.rpc('enviar_notificacao', {
      p_alvo: alvo, p_destino: destino, p_titulo: titulo, p_mensagem: $('notif-mensagem').value.trim() || null,
    });
    $('notif-enviar').disabled = false;
    if (error) return falha(BD.mensagemErro(error));
    $('notif-titulo').value = '';
    $('notif-mensagem').value = '';
    BD.toast(`Notificação enviada para ${para}${alvo === 'cargo' ? ` (${data} usuário${data === 1 ? '' : 's'} hoje)` : ''}.`, 'ok');
  });

  $('perfil-novo').addEventListener('click', () => {
    const el = $('perfis-lista');
    if (el.querySelector('.vazio')) el.innerHTML = '';
    el.insertAdjacentHTML('beforeend', cartaoPerfil({ id: `novo-${++novoPerfilSeq}`, nome: '', permissoes: ['ver_calculadora'], cargos: [] }));
    aplicarRequisitos(el.lastElementChild, false);
    el.lastElementChild.querySelector('.perfil-nome').focus();
  });

  $('perfis-lista').addEventListener('change', (e) => {
    if (!e.target.matches('[data-permissao]')) return;
    aplicarRequisitos(e.target.closest('[data-perfil]'), !meuPerfil.lider);
  });

  $('perfis-lista').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-remover-perfil]');
    if (!btn) return;
    const card = btn.closest('[data-perfil]');
    const id = card.dataset.perfil;
    const usuarios = cache.vendedores.filter((v) => v.perfil_id === id).length;
    if (usuarios && !confirm(`${usuarios} usuário(s) usam este perfil e ficarão só com o perfil padrão e o que os cargos derem. Excluir mesmo? (só vale ao salvar)`)) return;
    card.remove();
  });

  function lerPerfis() {
    return [...document.querySelectorAll('#perfis-lista [data-perfil]')].map((card) => ({
      id: card.dataset.perfil,
      nome: card.querySelector('.perfil-nome').value.replace(/\s+/g, ' ').trim(),
      permissoes: [...card.querySelectorAll('[data-permissao]:checked')].map((i) => i.dataset.permissao),
      cargos: [...card.querySelectorAll('[data-cargo]:checked')].map((i) => i.dataset.cargo),
    }));
  }

  // "500.000", "500.000,50" ou "500000" → número.
  function lerValorBR(texto) {
    let t = String(texto || '').replace(/[^\d.,]/g, '');
    if (t.includes(',')) t = t.replace(/\./g, '').replace(',', '.');
    else if ((t.match(/\./g) || []).length > 1 || /\.\d{3}$/.test(t)) t = t.replace(/\./g, '');
    return Number(t) || 0;
  }
  // Quantia por vez das máquinas: mostra com separador de milhar ao sair do campo.
  $('aba-gestao').addEventListener('focusout', (e) => {
    if (!e.target.matches('.maq-capacidade, .campo-valor')) return;
    const n = lerValorBR(e.target.value);
    if (n) e.target.value = n.toLocaleString('pt-BR', { maximumFractionDigits: 2 });
  });

  // Lavagem para membro: o desconto mínimo é o custo (máquina ativa mais cara + secagem do serviço), em %.
  function custoMinimoMembro() {
    const servicos = cache.produtos.filter((p) => p.servico && p.ativo);
    const taxas = [...document.querySelectorAll('#maquinas-lavagem [data-maquina]')]
      .filter((l) => l.querySelector('.maq-ativo').checked).map((l) => Number(l.querySelector('.maq-taxa').value) || 0);
    const maquina = Math.max(0, ...(taxas.length ? taxas : servicos.map((p) => Number(p.taxa_maquina) || 0)));
    const secagem = Math.max(0, ...servicos.map((p) => Number(p.taxa_secagem) || 0));
    return Math.ceil((100 - (100 - maquina) * (100 - secagem) / 100) * 100 - 1e-6) / 100;
  }
  function mostrarMinimoMembro() {
    const minimo = custoMinimoMembro();
    const valor = $('cfg-membro').value;
    $('cfg-membro-minimo').textContent = `Mínimo: ${pct(minimo)} (custo da máquina + secagem).`;
    $('cfg-membro').classList.toggle('invalido', valor !== '' && Number(valor) < minimo);
  }
  $('aba-gestao').addEventListener('input', (e) => {
    if (e.target.matches('#cfg-membro, .maq-taxa, .maq-ativo')) mostrarMinimoMembro();
  });

  $('permissoes-salvar').addEventListener('click', async () => {
    const pct = Number($('cfg-comissao').value);
    if (!(pct >= 0 && pct <= 100)) return BD.toast('A comissão deve ficar entre 0 e 100%.', 'erro');
    // Bonificação semanal (ações e P1): de 0 a 100%.
    const bonusAcao = Number($('cfg-bonus-acao').value || 0);
    const bonusP1 = Number($('cfg-bonus-p1').value || 0);
    if (!(bonusAcao >= 0 && bonusAcao <= 100) || !(bonusP1 >= 0 && bonusP1 <= 100)) return BD.toast('A bonificação deve ficar entre 0 e 100%.', 'erro');
    // Metas semanais (dinheiro, sem centavos): 0 = sem meta.
    const metaAcao = Math.round(lerValorBR($('cfg-meta-acao').value));
    const metaP1 = Math.round(lerValorBR($('cfg-meta-p1').value));
    // Máquinas de lavagem e impressoras: cada uma com os seus valores.
    let maquinas;
    let itensP1;
    try { maquinas = lerMaquinas(); itensP1 = lerP1Itens(); } catch (erro) { return BD.toast(erro.message, 'erro'); }
    // Lavagem para membro: vazio = só o custo; informado, não pode ficar abaixo dele.
    const membro = $('cfg-membro').value === '' ? 0 : Number($('cfg-membro').value);
    const minimoMembro = custoMinimoMembro();
    if ($('cfg-membro').validity.badInput || !(membro >= 0 && membro <= 100) || ($('cfg-membro').value !== '' && membro < minimoMembro)) {
      $('cfg-membro').focus();
      return BD.toast(`O desconto da lavagem para membro deve ficar entre ${String(minimoMembro).replace('.', ',')}% (o custo da máquina + secagem) e 100%.`, 'erro');
    }
    const perfis = lerPerfis();
    const semNome = perfis.find((p) => p.nome.length < 2);
    if (semNome) return BD.toast('Dê um nome (2 letras ou mais) a cada perfil.', 'erro');
    const nomes = perfis.map((p) => semAcento(p.nome));
    if (nomes.some((n, i) => nomes.indexOf(n) !== i)) return BD.toast('Há dois perfis com o mesmo nome.', 'erro');

    const botao = $('permissoes-salvar');
    botao.disabled = true;
    try {
      const mesmo = (x, y) => JSON.stringify([...(x || [])].sort()) === JSON.stringify([...(y || [])].sort());
      // Apagados, alterados e novos.
      const ficam = new Set(perfis.map((p) => p.id));
      for (const p of perfisOriginais.filter((o) => !ficam.has(o.id))) {
        falhou(await db.from('perfis').delete().eq('id', p.id));
      }
      for (const [i, p] of perfis.entries()) {
        const dados = { nome: p.nome, permissoes: p.permissoes, cargos: p.cargos, ordem: (i + 1) * 10 };
        if (p.id.startsWith('novo-')) {
          falhou(await db.from('perfis').insert(dados));
        } else {
          const o = perfisOriginais.find((x) => x.id === p.id);
          if (!o || o.nome !== p.nome || !mesmo(o.permissoes, p.permissoes) || !mesmo(o.cargos, p.cargos) || o.ordem !== dados.ordem) {
            falhou(await db.from('perfis').update(dados).eq('id', p.id));
          }
        }
      }
      await salvarMaquinas(maquinas);
      await salvarP1Itens(itensP1);
      falhou(await db.from('configuracoes').update({
        nome_organizacao: $('cfg-nome').value.trim() || 'Blue Dragons',
        moeda: $('cfg-moeda').value || 'R$ ',
        percentual_comissao: pct / 100,
        percentual_membro: membro,
        relatorio_automatico: $('cfg-automatico').checked,
        relatorio_dia: Number($('cfg-relatorio-dia').value),
        relatorio_hora: $('cfg-relatorio-hora').value || '09:00',
        percentual_bonus_acao: bonusAcao / 100,
        percentual_bonus_p1: bonusP1 / 100,
        meta_acao: metaAcao,
        meta_p1: metaP1,
        limite_itens_p1: Math.round(lerValorBR($('cfg-limite-p1').value)),
        atualizado_em: new Date().toISOString(),
      }).eq('id', 1));
      BD.moeda = $('cfg-moeda').value || 'R$ ';
      BD.toast('Gestão salva.', 'ok');
    } catch (erro) {
      BD.toast(BD.mensagemErro(erro), 'erro');
    } finally {
      botao.disabled = false;
      carregarGestao();
    }
  });

  $('cfg-carregar-cargos').addEventListener('click', async () => {
    await sincronizarNomes(null, false);
    carregarGestao();
  });

  // ================================================================ configurações / Discord (só DEV)

  const REGEX_WEBHOOK = /^https:\/\/(canary\.|ptb\.)?(discord|discordapp)\.com\/api\/webhooks\/\d+\/[\w-]+$/;
  // O bot entra como Administrador do servidor (cobre nomes, cargos e o fórum de parceiros).
  const PERMISSOES_BOT = '8';
  let configAtual = {};
  let statusBot = {};

  function linkConvite(servidor) {
    if (!statusBot.app_id) return '';
    return `https://discord.com/oauth2/authorize?client_id=${statusBot.app_id}&scope=bot&permissions=${PERMISSOES_BOT}`
      + (servidor ? `&guild_id=${servidor}&disable_guild_select=true` : '');
  }

  async function carregarConfig() {
    const { data, error } = await db.from('configuracoes').select('*').eq('id', 1).single();
    if (error) return BD.toast(BD.mensagemErro(error), 'erro');
    configAtual = data;
    $('cfg-webhook-vendas').value = data.webhook_vendas || '';
    $('cfg-webhook-relatorios').value = data.webhook_relatorios || '';
    $('cfg-webhook-pagamentos').value = data.webhook_pagamentos || '';
    $('cfg-webhook-prints').value = data.webhook_prints || '';
    $('cfg-webhook-lavagens').value = data.webhook_lavagens || '';
    $('cfg-notificar').checked = data.notificar_vendas;
    $('cfg-automatico').checked = data.relatorio_automatico;
    $('cfg-relatorio-dia').value = String(data.relatorio_dia || 1);
    $('cfg-relatorio-hora').value = String(data.relatorio_hora || '09:00').slice(0, 5);
    $('cfg-site-url').value = data.site_url || '';
    $('cfg-categoria').value = data.discord_categoria_parceiros || '';
    $('cfg-nome').value = data.nome_organizacao;
    $('cfg-moeda').value = data.moeda;
    $('cfg-comissao').value = Math.round(Number(data.percentual_comissao) * 1000) / 10;
    $('cfg-membro').value = Number(data.percentual_membro) || '';
    if (cache.produtos.length) mostrarMinimoMembro();
    $('cfg-bonus-acao').value = Math.round(Number(data.percentual_bonus_acao || 0) * 1000) / 10;
    $('cfg-bonus-p1').value = Math.round(Number(data.percentual_bonus_p1 || 0) * 1000) / 10;
    $('cfg-meta-acao').value = Number(data.meta_acao) ? Number(data.meta_acao).toLocaleString('pt-BR') : '';
    $('cfg-meta-p1').value = Number(data.meta_p1) ? Number(data.meta_p1).toLocaleString('pt-BR') : '';
    $('cfg-limite-p1').value = Number(data.limite_itens_p1) ? Number(data.limite_itens_p1).toLocaleString('pt-BR') : '';
    $('cfg-webhook-acoes').value = data.webhook_acoes || '';
    $('cfg-webhook-p1').value = data.webhook_p1 || '';
    $('cfg-canal-escalacoes').value = data.discord_canal_escalacoes || '';
    $('cfg-botoes-status').textContent = data.discord_chave_publica ? 'Chave do bot gravada. Se os botões não responderem, clique em Ativar botões de novo.'
      : '⚠️ Os botões Participar / Sair ainda não foram ativados.';
    $('cfg-servidor').value = data.discord_servidor_id || '';
    if (meuPerfil.dev) { atualizarStatusBot().then(carregarAparenciaBot); atualizarStatusForum(); }
    BD.moeda = data.moeda || BD.moeda;
  }

  $('form-config').addEventListener('submit', async (e) => {
    e.preventDefault();
    const vendas = $('cfg-webhook-vendas').value.trim();
    const relatorios = $('cfg-webhook-relatorios').value.trim();
    const pagamentos = $('cfg-webhook-pagamentos').value.trim();
    const prints = $('cfg-webhook-prints').value.trim();
    const lavagens = $('cfg-webhook-lavagens').value.trim();
    const acoes = $('cfg-webhook-acoes').value.trim();
    const p1 = $('cfg-webhook-p1').value.trim();
    for (const url of [vendas, relatorios, pagamentos, prints, lavagens, acoes, p1]) {
      if (url && !REGEX_WEBHOOK.test(url)) return BD.toast('URL de webhook do Discord inválida.', 'erro');
    }
    const escalacoes = $('cfg-canal-escalacoes').value.trim();
    if (escalacoes && !/^\d{17,20}$/.test(escalacoes)) return BD.toast('ID do canal de escalações inválido: deve ter de 17 a 20 números.', 'erro');
    const categoria = $('cfg-categoria').value.trim();
    if (categoria && !/^\d{17,20}$/.test(categoria)) return BD.toast('ID da categoria inválido: deve ter de 17 a 20 números.', 'erro');
    let site = $('cfg-site-url').value.trim() || 'https://lorddarkspy.github.io/BlueDragons-Calc/';
    if (!/^https:\/\//.test(site)) return BD.toast('O endereço do site precisa começar com https://', 'erro');
    if (!site.endsWith('/')) site += '/';
    const botao = $('cfg-salvar');
    botao.disabled = true;
    const { error } = await db.from('configuracoes').update({
      webhook_vendas: vendas || null,
      webhook_relatorios: relatorios || null,
      webhook_pagamentos: pagamentos || null,
      webhook_prints: prints || null,
      webhook_lavagens: lavagens || null,
      webhook_acoes: acoes || null,
      webhook_p1: p1 || null,
      discord_canal_escalacoes: escalacoes || null,
      notificar_vendas: $('cfg-notificar').checked,
      site_url: site,
      discord_categoria_parceiros: categoria || null,
      atualizado_em: new Date().toISOString(),
    }).eq('id', 1);
    botao.disabled = false;
    BD.toast(error ? BD.mensagemErro(error) : 'Configurações salvas.', error ? 'erro' : 'ok');
    if (!error) {
      const mudouCategoria = (categoria || null) !== (configAtual.discord_categoria_parceiros || null);
      await carregarConfig();
      if (mudouCategoria && categoria) sincronizarForum();
    }
  });

  async function atualizarStatusBot() {
    const { data, error } = await db.rpc('discord_status');
    const el = $('cfg-bot-status');
    if (error) { el.textContent = BD.mensagemErro(error); return; }
    statusBot = data || {};
    el.textContent = data.bot_configurado ? '✅ Token do bot salvo. Para trocar, cole um novo token.' : '⚠️ Nenhum token salvo ainda.';
    const link = linkConvite(configAtual.discord_servidor_id);
    $('cfg-convite').hidden = !link;
    $('cfg-convite-link').href = link || '#';
  }

  // ---------------------------------------------------------------- aparência do bot no servidor

  let fotoBot = null; // data:image/… escolhida e ainda não aplicada

  function mostrarAparenciaBot(a) {
    $('bot-foto').src = a.foto_servidor || a.foto_padrao;
    $('bot-nome').value = a.apelido || '';
    $('bot-nome').placeholder = a.usuario || 'Nome do bot';
    $('bot-status').textContent = `Aparece como ${a.apelido || a.usuario}` + (a.foto_servidor ? ' · foto própria do servidor' : ' · foto padrão do bot');
  }

  async function carregarAparenciaBot() {
    if (!configAtual.discord_servidor_id || !statusBot.bot_configurado) {
      $('bot-status').textContent = 'Salve o token do bot e configure o servidor primeiro.';
      return;
    }
    const { data, error } = await db.rpc('bot_aparencia');
    if (error) { $('bot-status').textContent = '⚠️ ' + BD.mensagemErro(error); return; }
    mostrarAparenciaBot(data);
  }

  // Recorta em quadrado e reduz para 512×512 (o Discord aceita até 10 MB, mas a imagem passa pelo banco).
  function prepararFotoBot(arquivo) {
    return new Promise((ok, erro) => {
      if (arquivo.type === 'image/gif' && arquivo.size <= 1000000) {
        const r = new FileReader();
        r.onload = () => ok(r.result); // GIF pequeno vai como está, para manter a animação
        r.onerror = () => erro(new Error('Não deu para ler a imagem.'));
        r.readAsDataURL(arquivo);
        return;
      }
      const img = new Image();
      const url = URL.createObjectURL(arquivo);
      img.onload = () => {
        URL.revokeObjectURL(url);
        const lado = Math.min(img.naturalWidth, img.naturalHeight);
        const c = document.createElement('canvas');
        c.width = c.height = Math.min(512, lado);
        c.getContext('2d').drawImage(img, (img.naturalWidth - lado) / 2, (img.naturalHeight - lado) / 2, lado, lado, 0, 0, c.width, c.height);
        let dados = c.toDataURL('image/png');
        if (dados.length > 1300000) dados = c.toDataURL('image/jpeg', 0.9);
        ok(dados);
      };
      img.onerror = () => { URL.revokeObjectURL(url); erro(new Error('Não deu para abrir a imagem.')); };
      img.src = url;
    });
  }

  $('bot-foto-arquivo').addEventListener('change', async (e) => {
    const arquivo = e.target.files[0];
    fotoBot = null;
    if (!arquivo) return;
    try {
      fotoBot = await prepararFotoBot(arquivo);
      $('bot-foto').src = fotoBot;
      $('bot-foto-remover').checked = false;
      $('bot-status').textContent = 'Prévia da foto nova. Clique em Aplicar no servidor.';
    } catch (err) {
      e.target.value = '';
      BD.toast(err.message, 'erro');
    }
  });

  $('bot-foto-remover').addEventListener('change', (e) => {
    if (e.target.checked) { fotoBot = null; $('bot-foto-arquivo').value = ''; }
  });

  $('bot-aplicar').addEventListener('click', async () => {
    const botao = $('bot-aplicar');
    botao.disabled = true;
    const { data, error } = await db.rpc('bot_aparencia_salvar', {
      p_nome: $('bot-nome').value.trim(),
      p_foto: fotoBot,
      p_remover_foto: $('bot-foto-remover').checked,
    });
    botao.disabled = false;
    if (error) return BD.toast(BD.mensagemErro(error), 'erro');
    fotoBot = null;
    $('bot-foto-arquivo').value = '';
    $('bot-foto-remover').checked = false;
    mostrarAparenciaBot(data);
    BD.toast('Aparência do bot atualizada no servidor.', 'ok');
  });

  $('cfg-convite-copiar').addEventListener('click', () => {
    const link = linkConvite(configAtual.discord_servidor_id);
    if (link) BD.copiar(link).then(() => BD.toast('Convite do bot copiado.', 'ok'));
  });

  $('cfg-salvar-token').addEventListener('click', async () => {
    const campo = $('cfg-token');
    const token = campo.value.trim();
    if (!token) return BD.toast('Cole o token do bot.', 'erro');
    const botao = $('cfg-salvar-token');
    botao.disabled = true;
    const { error } = await db.rpc('salvar_token_bot', { p_token: token });
    botao.disabled = false;
    if (error) return BD.toast(BD.mensagemErro(error), 'erro');
    campo.value = '';
    BD.toast('Token salvo no cofre do Supabase.', 'ok');
    atualizarStatusBot();
  });

  document.querySelectorAll('[data-testar]').forEach((b) => b.addEventListener('click', async () => {
    const url = $(b.dataset.testar).value.trim();
    if (!REGEX_WEBHOOK.test(url)) return BD.toast('Cole uma URL de webhook do Discord válida.', 'erro');
    b.disabled = true;
    const { error } = await db.rpc('testar_webhook', { p_url: url });
    b.disabled = false;
    BD.toast(error ? BD.mensagemErro(error) : 'Mensagem de teste enviada. Confira o canal no Discord.', error ? 'erro' : 'ok');
  }));

  $('cfg-testar-escalacoes').addEventListener('click', async (e) => {
    e.target.disabled = true;
    const { error } = await db.rpc('testar_canal_escalacoes', { p_canal: $('cfg-canal-escalacoes').value.trim() });
    e.target.disabled = false;
    BD.toast(error ? BD.mensagemErro(error) : 'Mensagem de teste enviada. Confira o canal no Discord.', error ? 'erro' : 'ok');
  });

  // Dois passos: grava a chave do bot e depois cadastra o endereço (o Discord testa a função na hora).
  $('cfg-ativar-botoes').addEventListener('click', async (e) => {
    e.target.disabled = true;
    let { error } = await db.rpc('ativar_botoes_escalacao', { p_passo: 1 });
    if (!error) ({ error } = await db.rpc('ativar_botoes_escalacao', { p_passo: 2 }));
    e.target.disabled = false;
    if (!error) $('cfg-botoes-status').textContent = '✅ Botões ativados.';
    BD.toast(error ? BD.mensagemErro(error) : 'Botões das escalações ativados.', error ? 'erro' : 'ok');
  });

  $('cfg-simulado').addEventListener('click', async () => {
    const botao = $('cfg-simulado');
    botao.disabled = true;
    const { error } = await db.rpc('enviar_relatorio_simulado');
    botao.disabled = false;
    BD.toast(error ? BD.mensagemErro(error) : '🧪 Relatório simulado enviado. Confira o canal de relatórios no Discord.', error ? 'erro' : 'ok');
  });

  // ---------------------------------------------------------------- fórum de parceiros

  function mostrarStatusForum(s) {
    const el = $('cfg-forum-status');
    const lista = $('cfg-forum-lista');
    if (!s || !s.ativo) {
      el.textContent = configAtual.discord_categoria_parceiros ? '⚠️ Salve o token do bot para ativar.' : 'Desligado (sem categoria).';
      lista.innerHTML = '';
      return;
    }
    if (s.ocupado) { el.textContent = '⏳ Já está sincronizando, tente em instantes.'; return; }
    const foruns = s.foruns || [];
    el.textContent = s.erro
      ? `⚠️ ${s.erro}`
      : `✅ ${foruns.length} fórum(ns), ${foruns.reduce((n, x) => n + Number(x.posts), 0)} post(s)`
        + (s.faltam ? ` · ${s.faltam} para publicar` : '')
        + (s.ok_em ? ` · última sincronização ${BD.dataHoraBR(s.ok_em)}` : '');
    lista.innerHTML = foruns.map((x) => `<span class="chip"># ${esc(x.nome)} <strong>${esc(String(x.posts))}</strong></span>`).join('');
    if (s.emojis !== undefined) {
      el.textContent += ` · 😀 ${s.emojis} emoji(s) de produto` + (s.emojis_faltam ? ` (${s.emojis_faltam} para criar)` : '');
      if (s.erro_emoji) el.textContent += ` · ⚠️ ${s.erro_emoji}`;
    }
  }

  async function atualizarStatusForum() {
    const { data, error } = await db.rpc('forum_status');
    if (error) { $('cfg-forum-status').textContent = BD.mensagemErro(error); return; }
    mostrarStatusForum(data);
  }

  async function sincronizarForum() {
    const botao = $('cfg-forum-sincronizar');
    botao.disabled = true;
    $('cfg-forum-status').textContent = '⏳ Sincronizando com o Discord…';
    const { data, error } = await db.rpc('forum_sincronizar_agora');
    botao.disabled = false;
    if (error) { $('cfg-forum-status').textContent = BD.mensagemErro(error); return; }
    mostrarStatusForum(data);
    if (data && data.ativo && !data.erro && data.faltam) BD.toast('Parte dos posts fica para o próximo minuto (o Discord limita as chamadas).', 'ok');
  }

  $('cfg-forum-sincronizar').addEventListener('click', () => {
    if (($('cfg-categoria').value.trim() || null) !== (configAtual.discord_categoria_parceiros || null)) {
      return BD.toast('Salve as configurações antes (a categoria mudou).', 'erro');
    }
    sincronizarForum();
  });

  // ---------------------------------------------------------------- trocar de servidor (com confirmação)

  function fecharModalServidor() { BD.fecharModal($('modal-servidor')); }

  $('cfg-trocar-servidor').addEventListener('click', () => {
    $('servidor-atual').textContent = configAtual.discord_servidor_id || 'nenhum';
    $('servidor-novo').value = '';
    $('servidor-confirmo').checked = false;
    $('servidor-erro').hidden = true;
    $('servidor-confirmar').disabled = false;
    $('servidor-passo-1').hidden = false;
    $('servidor-passo-2').hidden = true;
    BD.abrirModal($('modal-servidor'), $('servidor-novo'));
  });

  $('form-servidor').addEventListener('submit', async (e) => {
    e.preventDefault();
    const erro = $('servidor-erro');
    const novoId = $('servidor-novo').value.trim();
    const falha = (msg) => { erro.textContent = msg; erro.hidden = false; };
    if (!/^\d{17,20}$/.test(novoId)) return falha('ID do servidor inválido: deve ter de 17 a 20 números.');
    if (novoId === configAtual.discord_servidor_id) return falha('Esse já é o servidor atual.');
    if (!$('servidor-confirmo').checked) return falha('Marque "Entendi e quero trocar de servidor" para confirmar.');
    $('servidor-confirmar').disabled = true;
    const { error } = await db.from('configuracoes').update({ discord_servidor_id: novoId, atualizado_em: new Date().toISOString() }).eq('id', 1);
    if (error) { $('servidor-confirmar').disabled = false; return falha(BD.mensagemErro(error)); }
    await carregarConfig();
    await atualizarStatusBot();
    const link = linkConvite(novoId);
    $('servidor-convite').hidden = !link;
    $('servidor-convite').href = link || '#';
    $('servidor-convite-copiar').hidden = !link;
    $('servidor-sem-token').hidden = !!link;
    $('servidor-passo-1').hidden = true;
    $('servidor-passo-2').hidden = false;
    BD.toast('Servidor do Discord trocado.', 'ok');
  });

  $('servidor-convite-copiar').addEventListener('click', () => {
    const link = linkConvite(configAtual.discord_servidor_id);
    if (link) BD.copiar(link).then(() => { $('servidor-convite-copiar').textContent = '✅ Convite copiado!'; });
  });
  $('modal-servidor').addEventListener('click', (e) => {
    if (e.target === $('modal-servidor') || e.target.closest('[data-fechar-servidor]')) fecharModalServidor();
  });
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !$('modal-servidor').hidden) fecharModalServidor(); });

  // ================================================================ logs de login

  // Data de criação da conta do Discord (vem dentro do próprio ID).
  function criacaoContaDiscord(id) {
    try {
      return new Date(Number((BigInt(id) >> 22n) + 1420070400000n)).toLocaleDateString('pt-BR');
    } catch (e) {
      return '';
    }
  }

  function resumoAparelho(ua) {
    ua = ua || '';
    const so = /iPhone|iPad/.test(ua) ? 'iPhone/iPad' : /Android/.test(ua) ? 'Android' : /Windows/.test(ua) ? 'Windows'
      : /Mac OS X/.test(ua) ? 'Mac' : /Linux/.test(ua) ? 'Linux' : '?';
    const nav = /Discord/i.test(ua) ? 'app do Discord' : /Instagram|FBAN|FBAV|WhatsApp/i.test(ua) ? 'navegador de app'
      : /OPR\//.test(ua) ? 'Opera' : /Edg\//.test(ua) ? 'Edge' : /SamsungBrowser/.test(ua) ? 'Samsung'
      : /CriOS|Chrome\//.test(ua) ? 'Chrome' : /FxiOS|Firefox\//.test(ua) ? 'Firefox' : /Safari\//.test(ua) ? 'Safari' : '?';
    return `${so} · ${nav}`;
  }

  async function carregarLogsLogin() {
    const status = $('logs-status');
    status.textContent = '⏳ Carregando…';
    const { data, error } = await db.rpc('logs_login', { p_limite: 200 });
    if (error) { status.textContent = ''; return erroNaTabela($('logs-tabela'), error); }
    status.textContent = `${data.length} registro${data.length === 1 ? '' : 's'}`;
    if (!data.length) {
      $('logs-tabela').innerHTML = '<p class="vazio">Nenhum login registrado ainda.</p>';
      return;
    }
    $('logs-tabela').innerHTML = `<table class="tabela-logs">
      <thead><tr><th>Quando</th><th>Aparelho</th><th>Conta que o Discord devolveu</th><th>Cadastro</th><th>Resultado</th></tr></thead>
      <tbody>${data.map((l) => {
        const d = l.dados || {};
        const api = d.discord_users_me && d.discord_users_me.corpo;
        // A API do Discord confirma a conta? (mesmo ID que o Supabase gravou)
        const confere = api && api.id ? (api.id === l.discord_id ? '✅ API do Discord confere' : `⚠️ API do Discord: ${esc(api.id)}`) : '';
        const conta = l.discord_id
          ? `<strong>${esc(l.discord_nome || '')}</strong> <span class="dica">@${esc((l.discord_usuario || '').replace(/#0$/, ''))}</span><br>
             <span class="dica">ID ${esc(l.discord_id)} · conta criada em ${criacaoContaDiscord(l.discord_id)}</span>${confere ? `<br><span class="dica">${confere}</span>` : ''}`
          : '<span class="dica">—</span>';
        const resultado = l.erro ? `<span class="etiqueta inativo">Erro</span> ${esc(l.erro)}`
          : !l.user_id ? '<span class="etiqueta inativo">Sem sessão</span>'
          : l.cadastro ? '<span class="etiqueta ativo">Entrou</span>' : '<span class="etiqueta inativo">Sem cadastro</span>';
        return `<tr>
          <td>${dataHoraBR(l.criado_em)}</td>
          <td>${esc(resumoAparelho(d.aparelho && d.aparelho.user_agent))}</td>
          <td>${conta}</td>
          <td>${l.cadastro ? esc(l.cadastro) : '<span class="dica">nenhum</span>'}</td>
          <td>${resultado}
            <details class="log-detalhes"><summary>ver tudo</summary><pre>${esc(JSON.stringify(d, null, 2))}</pre></details></td>
        </tr>`;
      }).join('')}</tbody></table>`;
  }
  $('logs-atualizar').addEventListener('click', carregarLogsLogin);

  // ================================================================ expurgo (só o DEV)

  const NOMES_EXPURGO = {
    vendas: 'vendas', pagamentos: 'pagamentos', parcerias: 'parcerias', novidades: 'novidades',
    logs_login: 'logs de login', solicitacoes: 'pedidos de cadastro', lavagens: 'lavagens', mochilas: 'pedidos da fila de craft',
  };
  const caixasExpurgo = () => [...document.querySelectorAll('#expurgo-opcoes input[type="checkbox"]')];
  const marcadosExpurgo = () => caixasExpurgo().filter((c) => c.checked).map((c) => c.value);

  function statusExpurgo(texto, tipo) {
    const s = $('expurgo-status');
    s.hidden = !texto;
    s.className = `status ${tipo || ''}`;
    s.textContent = texto || '';
  }

  function atualizarBotaoExpurgo() {
    $('expurgo-executar').disabled = !marcadosExpurgo().length || $('expurgo-confirmacao').value.trim() !== 'APAGAR';
  }

  async function carregarExpurgo() {
    document.querySelectorAll('[data-contagem]').forEach((e) => { e.textContent = '…'; });
    const { data, error } = await db.rpc('expurgo_contagens');
    if (error) {
      document.querySelectorAll('[data-contagem]').forEach((e) => { e.textContent = ''; });
      return statusExpurgo(BD.mensagemErro(error), 'erro');
    }
    document.querySelectorAll('[data-contagem]').forEach((e) => {
      const n = Number(data[e.dataset.contagem] || 0);
      let texto = `${n.toLocaleString('pt-BR')} registro${n === 1 ? '' : 's'}`;
      if (e.dataset.contagem === 'vendas' && data.prints) texto += ` · ${data.prints} print${data.prints === 1 ? '' : 's'}`;
      if (e.dataset.contagem === 'parcerias' && data.imagens_parcerias) texto += ` · ${data.imagens_parcerias} imagem${data.imagens_parcerias === 1 ? '' : 'ns'}`;
      e.textContent = texto;
    });
  }

  // Apaga do Storage em lotes (a API aceita listas, mas lotes menores evitam pedidos enormes).
  async function apagarArquivos(bucket, caminhos) {
    let falhas = 0;
    for (let i = 0; i < caminhos.length; i += 100) {
      const { error } = await db.storage.from(bucket).remove(caminhos.slice(i, i + 100));
      if (error) falhas += Math.min(100, caminhos.length - i);
    }
    return falhas;
  }

  caixasExpurgo().forEach((c) => c.addEventListener('change', atualizarBotaoExpurgo));
  $('expurgo-confirmacao').addEventListener('input', atualizarBotaoExpurgo);

  $('form-expurgo').addEventListener('submit', async (e) => {
    e.preventDefault();
    const itens = marcadosExpurgo();
    if (!itens.length || $('expurgo-confirmacao').value.trim() !== 'APAGAR') return;
    const botao = $('expurgo-executar');
    botao.disabled = true;
    statusExpurgo('⏳ Apagando…', 'info');
    const { data, error } = await db.rpc('expurgar', { p_itens: itens, p_confirmacao: 'APAGAR' });
    if (error) {
      statusExpurgo(BD.mensagemErro(error), 'erro');
      atualizarBotaoExpurgo();
      return;
    }
    const arquivos = data.arquivos || {};
    let falhas = 0;
    if (arquivos.prints && arquivos.prints.length) falhas += await apagarArquivos('prints', arquivos.prints);
    if (arquivos.parcerias && arquivos.parcerias.length) falhas += await apagarArquivos('parcerias', arquivos.parcerias);

    const resumo = Object.entries(data.apagados || {})
      .map(([k, n]) => `${Number(n).toLocaleString('pt-BR')} ${NOMES_EXPURGO[k] || k}`).join(', ');
    const totalArquivos = (arquivos.prints || []).length + (arquivos.parcerias || []).length;
    statusExpurgo(`✅ Apagado: ${resumo}${totalArquivos ? ` e ${totalArquivos - falhas} arquivo(s)` : ''}.`
      + (falhas ? ` ⚠️ ${falhas} arquivo(s) não saíram do Storage.` : ''), falhas ? 'erro' : 'ok');
    BD.toast('Expurgo concluído.', 'ok');
    caixasExpurgo().forEach((c) => { c.checked = false; });
    $('expurgo-confirmacao').value = '';
    atualizarBotaoExpurgo();
    await Promise.all([carregarExpurgo(), carregarListasBase(), itens.includes('logs_login') && carregarLogsLogin()]);
  });

  // ================================================================ início

  db.auth.onAuthStateChange((evento) => {
    if (evento === 'SIGNED_OUT') { painelIniciado = false; verificarAcesso(); }
  });
  verificarAcesso();
})();
