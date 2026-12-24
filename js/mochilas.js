// Fabricação nas impressoras 3D (página Fabricação, aba 🎒 Mochilas): fila dos produtos marcados "vai para a fila"
// (não serviços), agendados pela calculadora com pista ou parceria e o cliente. Cada unidade gasta o craft do produto;
// cada impressora (Gestão, com os seus upgrades) faz até a capacidade dela por rodada, no tempo dela. O pedido é dividido
// em lotes entre as impressoras livres (plano por máquina, BD.planoMaquinas). Ao concluir, registra-se a venda (como na lavagem).
(function () {
  const { db, esc } = BD;
  const $ = (id) => document.getElementById(id);
  if (!db) return;

  let perfil = null;
  let cfg = { impressoras: 0, lista: [] };
  let produtos = []; // preços atuais (estimativa da venda)
  let parcerias = [];
  let ativas = [];
  let historico = [];
  let ocupado = false;
  let editando = null; // pedido aberto no formulário (nulo = novo)
  let cancelando = null;
  const pode = (p) => BD.pode(perfil, p);
  const num = (n) => Number(n || 0).toLocaleString('pt-BR');
  const hora = (ms) => new Date(ms).toLocaleTimeString('pt-BR', { hour: '2-digit', minute: '2-digit', second: '2-digit' });
  const plural = (n, um, varios) => `${num(n)} ${Number(n) === 1 ? um : varios}`;

  const ETAPAS = {
    fila: ['⏳', 'Na fila', 'pendente'],
    fabricando: ['🖨️', 'Fabricando', 'parceria'],
    concluida: ['✅', 'Pronta', 'ativo'],
    cancelada: ['✖', 'Cancelada', 'inativo'],
  };

  // ---------------------------------------------------------------- conta (mesma do banco)
  // Plano do pedido (s) nas impressoras dadas (padrão: todas).
  // Cada impressora usa a melhoria dela para a categoria do produto; sem melhoria, o tempo e a quantidade padrão.
  const categoriaDe = (m) => (produtos.find((p) => p.id === m.produto_id) || {}).categoria;
  function plano(qtd, categoria, lista = cfg.lista) {
    return BD.planoMaquinas('impressora', qtd, lista.map((i) => {
      const mel = (i.melhorias || {})[categoria] || {};
      return { ...i, tempo: mel.tempo ?? i.tempo, capacidade: mel.capacidade ?? i.capacidade };
    }));
  }
  // Duração gravada (s): "duracao" (plano); pedidos antigos, a conta antiga.
  const duracaoDe = (m) => (m.duracao != null ? Number(m.duracao) : (Number(m.segundos) || 0) * (Number(m.lotes) || 1));
  // Materiais de outro total: os do pedido divididos pela quantidade dele (o craft por unidade) × a nova quantidade.
  const materiaisDe = (m, qtd) => (m.materiais || []).map((x) => ({ material: x.material, quantidade: Number(x.quantidade) / (Number(m.quantidade) || 1) * qtd }));
  // Soma os materiais de vários pedidos.
  function somarMateriais(lista) {
    const mapa = new Map();
    lista.forEach((m) => (m.materiais || []).forEach((x) => mapa.set(x.material, (mapa.get(x.material) || 0) + Number(x.quantidade))));
    return [...mapa].map(([material, quantidade]) => ({ material, quantidade }));
  }
  const materiaisTexto = (lista) => (lista || []).map((m) => `${num(m.quantidade)} ${esc(m.material)}`).join(' · ');
  function tempoTexto(seg) {
    const s = Math.max(0, Math.ceil(seg));
    return s < 60 ? `${s} s` : BD.tempoTexto(s / 60);
  }

  // ---------------------------------------------------------------- previsão
  function impressorasLivres() {
    const ocupadas = new Set(ativas.filter((m) => m.status === 'fabricando').flatMap((m) => m.impressoras_ids || []));
    return cfg.lista.filter((i) => !ocupadas.has(i.id)).length;
  }
  // Cada pedido fabricando ocupa as suas impressoras até o fim; cada um da fila, na ordem, começa quando a primeira fica
  // livre e é dividido entre as livres nesse momento.
  function previsoes() {
    const agora = Date.now();
    const livreEm = Object.fromEntries(cfg.lista.map((i) => [i.id, agora]));
    const mapa = {};
    ativas.filter((m) => m.status === 'fabricando').forEach((m) => {
      const inicio = new Date(m.iniciada_em).getTime();
      const fim = inicio + duracaoDe(m) * 1000;
      mapa[m.id] = { inicio, fim, impressoras: Number(m.impressoras) || 1, lotes: Number(m.lotes) || 1 };
      (m.impressoras_ids || []).forEach((id) => { if (id in livreEm) livreEm[id] = Math.max(agora, fim); });
    });
    ativas.filter((m) => m.status === 'fila').forEach((m) => {
      if (!cfg.lista.length) return;
      const inicio = Math.min(...Object.values(livreEm));
      const p = plano(m.quantidade, categoriaDe(m), cfg.lista.filter((i) => livreEm[i.id] <= inicio));
      const fim = inicio + p.duracao * 1000;
      mapa[m.id] = { inicio, fim, impressoras: p.maquinas.length, lotes: p.lotes };
      p.maquinas.forEach((i) => { livreEm[i.id] = fim; });
    });
    const tempos = Object.values(livreEm);
    return { mapa, vazia: tempos.length ? Math.max(...tempos) : agora, agora };
  }

  // ---------------------------------------------------------------- render

  function botao(acao, id, texto, classe = 'botao', extra = '') {
    return `<button type="button" class="${classe} botao-pequeno" data-mochila-acao="${acao}" data-id="${esc(id)}"${extra}>${texto}</button>`;
  }

  function acoes(m, i, lista) {
    const b = [];
    // Concluído sem venda: registrar a venda (quem registra vendas).
    if (m.status === 'concluida' && !m.venda_id && pode('registrar_venda')) b.push(botao('vender', m.id, '🧾 Registrar venda', 'botao-primario'));
    if (!pode('gerenciar_mochilas')) return b.length ? `<div class="lavagem-acoes">${b.join('')}</div>` : '';
    if (m.status === 'fila') {
      b.push(botao('subir', m.id, '⬆️', 'botao', i === 0 ? ' disabled title="Já é o primeiro"' : ' title="Subir na fila"'));
      b.push(botao('descer', m.id, '⬇️', 'botao', i === lista.length - 1 ? ' disabled title="Já é o último"' : ' title="Descer na fila"'));
      b.push(botao('iniciar', m.id, '▶️ Iniciar fabricação', 'botao-primario',
        impressorasLivres() < 1 ? ' disabled title="Todas as impressoras estão ocupadas: conclua um pedido para iniciar o próximo"' : ''));
      b.push(botao('editar', m.id, '✏️ Editar'));
    }
    if (m.status === 'fabricando') {
      b.push(botao('concluir', m.id, '✅ Concluir', 'botao-primario'));
      b.push(botao('voltar', m.id, '↩️ Voltar para a fila'));
    }
    if (['fila', 'fabricando'].includes(m.status)) b.push(botao('cancelar', m.id, '✖ Cancelar', 'botao-perigo'));
    if (m.status === 'concluida' && !m.venda_id) b.push(botao('voltar', m.id, '↩️ Desfazer conclusão'));
    if (m.status === 'cancelada') b.push(botao('reabrir', m.id, '♻️ Reabrir (volta ao fim da fila)'));
    return `<div class="lavagem-acoes">${b.join('')}</div>`;
  }

  function cartao(m, i, lista, prev) {
    const [icone, etapa, cor] = ETAPAS[m.status] || ['', m.status, ''];
    const p = prev && prev.mapa[m.id];
    const lotes = (p && p.lotes) || Number(m.lotes) || 1;
    const impTexto = p ? ` · ${plural(lotes, 'lote', 'lotes')} em ${plural(p.impressoras, 'impressora', 'impressoras')}` : '';
    let tempo = '';
    if (m.status === 'fila' && p) {
      tempo = `⏱ ${tempoTexto((p.fim - p.inicio) / 1000)}${impTexto} · começa ${p.inicio <= prev.agora + 1000 ? 'agora' : `em ~${tempoTexto((p.inicio - prev.agora) / 1000)} (${hora(p.inicio)})`} · pronto ~${hora(p.fim)}`;
    } else if (m.status === 'fabricando' && p) {
      const total = p.fim - p.inicio;
      const pct = total > 0 ? Math.min(100, Math.max(0, ((prev.agora - p.inicio) / total) * 100)) : 100;
      const falta = (p.fim - prev.agora) / 1000;
      tempo = `<div class="lavagem-progresso" aria-hidden="true"><span style="width:${pct.toFixed(1)}%"></span></div>`
        + (falta > 0
          ? `⏱ faltam ~${tempoTexto(falta)} (pronto ~${hora(p.fim)})${impTexto}`
          : `✅ pronto às ${hora(p.fim)}: conclua para liberar ${p.impressoras > 1 ? 'as impressoras' : 'a impressora'}`);
    } else if (m.status === 'concluida') {
      tempo = `✅ concluído em ${BD.dataHoraBR(m.concluida_em)}`;
    } else if (m.status === 'cancelada') {
      tempo = `✖ cancelado em ${BD.dataHoraBR(m.cancelada_em)}${m.cancelada_motivo ? ': ' + esc(m.cancelada_motivo) : ''}`;
    }
    return `
      <article class="lavagem-item lavagem-${esc(m.status)}">
        <div class="lavagem-topo">
          ${m.status === 'fila' ? `<span class="lavagem-posicao">${i + 1}º</span>` : ''}
          <div class="lavagem-cliente">
            <strong>🖨️ ${num(m.quantidade)}× ${esc(m.produto_nome || 'Produto')}</strong> <span class="dica">#${m.numero}</span>
            ${!m.com_parceria && m.nome ? `<div class="lavagem-dados">Cliente: ${esc(m.nome)}</div>` : ''}
          </div>
          <div class="lavagem-etiquetas"><span class="etiqueta ${cor}">${icone} ${etapa}</span>${m.com_parceria
            ? `<span class="etiqueta parceria">🤝 Parceria${m.parceria_nome ? ' — ' + esc(m.parceria_nome) : ''}</span>`
            : '<span class="etiqueta sem-valor">🛣️ Pista</span>'}</div>
        </div>
        <ul class="lavagem-valores">
          <li><span>🧵 Materiais</span><strong>${materiaisTexto(m.materiais)}</strong></li>
        </ul>
        <p class="lavagem-tempo">${tempo}</p>
        ${m.observacao ? `<p class="dica">📝 ${esc(m.observacao)}</p>` : ''}
        <p class="dica">Agendado por ${esc(m.criado_por_nome || '—')} em ${esc(BD.dataHoraBR(m.criado_em))}${m.venda_numero ? ` · 🧾 venda #${m.venda_numero}` : ''}${m.atualizado_por ? ` · última ação: ${esc(m.atualizado_por)}` : ''}</p>
        ${acoes(m, i, lista)}
      </article>`;
  }

  function renderizar() {
    const prev = previsoes();
    const fila = ativas.filter((m) => m.status === 'fila');
    const andamento = ativas.filter((m) => m.status === 'fabricando');
    $('mochilas-andamento').innerHTML = andamento.length
      ? andamento.map((m, i) => cartao(m, i, andamento, prev)).join('')
      : '<p class="vazio">Nenhuma impressora fabricando.</p>';
    $('mochilas-fila').innerHTML = fila.length
      ? fila.map((m, i) => cartao(m, i, fila, prev)).join('')
      : '<p class="vazio">A fila está vazia. 🐉</p>';
    $('mochilas-historico').innerHTML = historico.length
      ? historico.map((m, i) => cartao(m, i, historico, null)).join('')
      : '<p class="vazio">Nenhum pedido concluído ou cancelado no período.</p>';

    const soma = (lista) => lista.reduce((s, m) => s + Number(m.quantidade || 0), 0);
    $('mochila-kpi-fila').textContent = fila.length;
    $('mochila-kpi-fila-qtd').textContent = fila.length ? plural(soma(fila), 'mochila', 'mochilas') : '';
    $('mochila-kpi-andamento').textContent = andamento.length;
    const livres = Math.max(0, impressorasLivres());
    $('mochila-kpi-impressoras').textContent = cfg.impressoras
      ? `${livres} de ${cfg.impressoras} impressora${cfg.impressoras > 1 ? 's' : ''} livre${livres === 1 ? '' : 's'}`
      : 'nenhuma impressora cadastrada (Gestão)';
    const livreEm = (prev.vazia - prev.agora) / 1000;
    $('mochila-kpi-tempo').textContent = livreEm >= 1 ? tempoTexto(livreEm) : 'agora';
    $('mochila-kpi-tempo-hora').textContent = livreEm >= 1 ? `~${hora(prev.vazia)}` : '';
    const inicioHoje = new Date(); inicioHoje.setHours(0, 0, 0, 0);
    const hoje = historico.filter((m) => m.status === 'concluida' && new Date(m.concluida_em) >= inicioHoje);
    const qtdHoje = soma(hoje);
    $('mochila-kpi-hoje').textContent = num(qtdHoje);
    $('mochila-kpi-hoje-materiais').textContent = qtdHoje ? somarMateriais(hoje).map((m) => `${num(m.quantidade)} ${m.material}`).join(' · ') : '';
    // Na aba Histórico: quantos concluídos ainda estão sem a venda registrada.
    const semVenda = historico.filter((m) => m.status === 'concluida' && !m.venda_id).length;
    $('aba-mochilas-pendentes').hidden = !semVenda;
    $('aba-mochilas-pendentes').textContent = semVenda ? `${semVenda} sem venda` : '';

    // Na aba do setor: quantos pedidos estão na fila ou fabricando.
    const contador = $('setor-mochilas-contador');
    contador.hidden = !ativas.length;
    contador.textContent = ativas.length ? String(ativas.length) : '';
  }

  function textoRegra() {
    $('mochilas-regra').textContent = 'Para agendar, monte o pedido na calculadora com os produtos marcados "Vai para a fila de fabricação" e use '
      + `🏭 Adicionar à fila de fabricação. Cada unidade gasta o craft do produto. ${plural(cfg.impressoras, 'impressora 3D', 'impressoras 3D')}`
      + (cfg.lista.length ? ` (${cfg.lista.map((i) => `${i.nome}: ${num(i.capacidade)} a cada ${tempoTexto(i.tempo)}${Object.entries(i.melhorias || {}).map(([c, v]) => `; ${c}: ${num(v.capacidade ?? i.capacidade)} a cada ${tempoTexto(v.tempo ?? i.tempo)}`).join('')}`).join(' · ')})` : '')
      + '; o pedido é dividido em lotes entre as impressoras livres, e as mais rápidas pegam mais (aba Gestão do painel). Ao concluir, registre a venda.';
  }

  // ---------------------------------------------------------------- dados

  async function carregarConfig() {
    const { data } = await db.rpc('fabricacao_config');
    if (data) cfg = { impressoras: (data.lista || []).length, lista: data.lista || [] };
    textoRegra();
  }

  async function carregar() {
    const dias = Number(document.querySelector('input[name="historico-mochilas"]:checked').value);
    const desde = new Date();
    desde.setHours(0, 0, 0, 0);
    desde.setDate(desde.getDate() - (dias - 1));
    const iso = desde.toISOString();
    const [resAtivas, resHist] = await Promise.all([
      db.from('mochilas').select('*').in('status', ['fila', 'fabricando']).order('posicao'),
      db.from('mochilas').select('*').in('status', ['concluida', 'cancelada'])
        .or(`concluida_em.gte.${iso},cancelada_em.gte.${iso}`).order('atualizado_em', { ascending: false, nullsFirst: false }).limit(200),
    ]);
    const erro = resAtivas.error || resHist.error;
    if (erro) {
      ['mochilas-andamento', 'mochilas-fila', 'mochilas-historico'].forEach((id) => {
        $(id).innerHTML = `<p class="status erro">${esc(BD.mensagemErro(erro))}</p>`;
      });
      return;
    }
    // Fabricando primeiro (quem começou antes), depois a fila na ordem.
    ativas = resAtivas.data.sort((a, b) => (a.status === 'fila') - (b.status === 'fila')
      || (a.status === 'fila' ? a.posicao - b.posicao : String(a.iniciada_em).localeCompare(String(b.iniciada_em))));
    historico = resHist.data;
    $('mochilas-atualizado').textContent = `Atualizado às ${new Date().toLocaleTimeString('pt-BR')}`;
    renderizar();
  }

  // ---------------------------------------------------------------- ações

  async function executar(acao, id, motivo) {
    if (ocupado) return false;
    ocupado = true;
    document.querySelectorAll('[data-mochila-acao]').forEach((b) => { b.disabled = true; });
    const { error } = await db.rpc('mochila_acao', { p_id: id, p_acao: acao, p_motivo: motivo || null });
    ocupado = false;
    if (error) {
      BD.toast(BD.mensagemErro(error), 'erro');
      renderizar();
      return false;
    }
    await carregar();
    return true;
  }

  document.addEventListener('click', async (e) => {
    const b = e.target.closest('[data-mochila-acao]');
    if (!b) return;
    const m = ativas.concat(historico).find((x) => x.id === b.dataset.id);
    if (!m) return;
    const acao = b.dataset.mochilaAcao;
    if (acao === 'editar') return abrirForm(m);
    if (acao === 'vender') return abrirVenda(m);
    if (acao === 'cancelar') {
      cancelando = m;
      $('cancelar-mochila-info').textContent = `#${m.numero} — ${plural(m.quantidade, 'unidade', 'unidades')}${m.nome ? ' para ' + m.nome : ''}`;
      $('cancelar-mochila-motivo').value = '';
      $('cancelar-mochila-erro').hidden = true;
      return BD.abrirModal($('modal-cancelar-mochila'), $('cancelar-mochila-motivo'));
    }
    const ok = await executar(acao, m.id);
    if (ok && acao === 'concluir') {
      // Concluiu: oferece registrar a venda (se ainda não tem venda).
      const atual = ativas.concat(historico).find((x) => x.id === m.id) || m;
      if (!atual.venda_id && pode('registrar_venda')) abrirVenda(atual);
      else BD.toast(`✅ Pedido #${m.numero} pronto: ${num(m.quantidade)}× ${m.produto_nome || 'produto'}.`, 'ok');
    }
  });

  // Formulário de edição de um pedido na fila (gerenciar_mochilas): quantidade, cliente (na pista) e observação.
  // Novos pedidos vêm da calculadora.
  function atualizarPrevia() {
    const qtd = Math.floor(Number($('mochila-quantidade').value) || 0);
    if (qtd < 1 || !editando) { $('mochila-previa').innerHTML = ''; return; }
    const p = plano(qtd, categoriaDe(editando));
    const mats = materiaisDe(editando, qtd);
    $('mochila-previa').innerHTML = `
      ${mats.length ? `<li><span>🧵 Materiais</span><strong>${materiaisTexto(mats.map((x) => ({ ...x, quantidade: Math.round(x.quantidade * 100) / 100 })))}</strong></li>` : ''}
      ${p ? `<li><span>🖨️ ${plural(p.lotes, 'lote', 'lotes')}</span><span>${plural(p.maquinas.length, 'impressora', 'impressoras')}</span></li>
      <li><span>⏱ Tempo (com todas as impressoras livres)</span><strong>${tempoTexto(p.duracao)}</strong></li>` : '<li><span>🖨️ Nenhuma impressora cadastrada na Gestão</span></li>'}`;
  }

  function abrirForm(m) {
    editando = m;
    $('mochila-titulo').textContent = `✏️ Editar pedido #${m.numero} — ${m.produto_nome || 'Mochila'}`;
    $('mochila-quantidade').value = m.quantidade;
    $('mochila-nome').value = m.nome || '';
    $('mochila-nome-bloco').hidden = !!m.com_parceria;
    $('mochila-observacao').value = m.observacao || '';
    $('mochila-erro').hidden = true;
    $('mochila-salvar').disabled = false;
    atualizarPrevia();
    BD.abrirModal($('modal-mochila'), $('mochila-quantidade'));
  }

  $('mochila-quantidade').addEventListener('input', atualizarPrevia);
  $('mochila-voltar').addEventListener('click', () => BD.fecharModal($('modal-mochila')));
  $('modal-mochila').addEventListener('click', (e) => { if (e.target === e.currentTarget) BD.fecharModal(e.currentTarget); });

  $('form-mochila').addEventListener('submit', async (e) => {
    e.preventDefault();
    const erro = (t) => { $('mochila-erro').textContent = t; $('mochila-erro').hidden = false; };
    const qtd = Number($('mochila-quantidade').value);
    if (!(Number.isInteger(qtd) && qtd >= 1 && qtd <= 100000)) return erro('Informe a quantidade (1 a 100.000).');
    if (!editando) return;
    const botao = $('mochila-salvar');
    botao.disabled = true;
    const { data, error } = await db.rpc('salvar_mochila', {
      p_id: editando.id,
      p_produto_id: null,
      p_quantidade: qtd,
      p_nome: $('mochila-nome').value.trim() || null,
      p_observacao: $('mochila-observacao').value.trim() || null,
    });
    botao.disabled = false;
    if (error) return erro(BD.mensagemErro(error));
    BD.fecharModal($('modal-mochila'));
    BD.toast(`Pedido #${data.numero} salvo.`, 'ok');
    carregar();
  });

  $('form-cancelar-mochila').addEventListener('submit', async (e) => {
    e.preventDefault();
    const motivo = $('cancelar-mochila-motivo').value.trim();
    const erro = (t) => { $('cancelar-mochila-erro').textContent = t; $('cancelar-mochila-erro').hidden = false; };
    if (motivo.length < 3) return erro('Informe o motivo do cancelamento.');
    const { error } = await db.rpc('mochila_acao', { p_id: cancelando.id, p_acao: 'cancelar', p_motivo: motivo });
    if (error) return erro(BD.mensagemErro(error));
    BD.fecharModal($('modal-cancelar-mochila'));
    carregar();
  });
  $('cancelar-mochila-voltar').addEventListener('click', () => BD.fecharModal($('modal-cancelar-mochila')));
  $('modal-cancelar-mochila').addEventListener('click', (e) => { if (e.target === e.currentTarget) BD.fecharModal(e.currentTarget); });

  $('mochilas-atualizar').addEventListener('click', carregar);
  document.querySelectorAll('input[name="historico-mochilas"]').forEach((r) => r.addEventListener('change', carregar));

  // Abas Fila / Histórico das mochilas.
  document.querySelectorAll('[data-aba-mochilas]').forEach((b) => b.addEventListener('click', () => {
    document.querySelectorAll('[data-aba-mochilas]').forEach((x) => x.setAttribute('aria-selected', String(x === b)));
    $('aba-mochilas-fila').hidden = b.dataset.abaMochilas !== 'fila';
    $('aba-mochilas-historico').hidden = b.dataset.abaMochilas !== 'historico';
  }));

  // Setores da página: 🫧 Lavagem e 🎒 Mochilas (a escolha fica salva neste navegador).
  function mostrarSetor(nome) {
    document.querySelectorAll('[data-setor]').forEach((b) => b.setAttribute('aria-selected', String(b.dataset.setor === nome)));
    $('setor-lavagem').hidden = nome !== 'lavagem';
    $('setor-mochilas').hidden = nome !== 'mochilas';
    BD.salvar('fabricacao-setor', nome);
    if (nome === 'mochilas' && perfil) renderizar();
  }
  document.querySelectorAll('[data-setor]').forEach((b) => b.addEventListener('click', () => mostrarSetor(b.dataset.setor)));

  // O tempo é de segundos: com pedido fabricando e a aba visível, o progresso anda a cada segundo.
  const visivel = () => !document.hidden && !$('setor-mochilas').hidden;
  setInterval(() => { if (perfil && visivel() && !ocupado && ativas.some((m) => m.status === 'fabricando')) renderizar(); }, 1000);
  setInterval(() => {
    if (perfil && !document.hidden && !ocupado && document.querySelector('.modal-fundo:not([hidden])') === null) carregar();
  }, 30000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden && perfil) carregar(); });

  // ---------------------------------------------------------------- venda do pedido concluído
  // Confirmação como a da calculadora: tipo, cliente, o produto × quantidade e o total estimado pelos preços atuais
  // (o banco refaz a conta ao registrar). Na parceria sem parceiro gravado, escolhe-se aqui.
  // Print opcional da venda, como na lavagem: colado (Ctrl+V) ou escolhido, enviado ao canal dos prints depois de registrar.
  let vendendo = null;
  let printsAtivo = false;
  let vendaPrint = null;
  const modalVenda = $('modal-venda-mochila');
  function definirVendaPrint(arquivo) {
    vendaPrint = arquivo;
    const img = $('fab-print-img');
    if (img.src) URL.revokeObjectURL(img.src);
    img.removeAttribute('src');
    if (arquivo) img.src = URL.createObjectURL(arquivo);
    $('fab-print-previa').hidden = !arquivo;
    $('fab-print-colar').hidden = !!arquivo;
  }
  async function receberVendaPrint(arquivo) {
    try {
      definirVendaPrint(await BD.prepararPrint(arquivo));
      $('fab-print-status').hidden = true;
    } catch (erro) {
      $('fab-print-status').textContent = '⚠️ ' + BD.mensagemErro(erro);
      $('fab-print-status').hidden = false;
    }
  }
  function precoDe(m) {
    const p = produtos.find((x) => x.id === m.produto_id);
    if (!p) return null;
    return Number(m.com_parceria && p.permite_parceria !== false ? p.preco_com_parceria : p.preco_sem_parceria);
  }
  function abrirVenda(m) {
    vendendo = m;
    const preco = precoDe(m);
    const precisaParceria = m.com_parceria && !m.parceria_id;
    $('venda-mochila-titulo').textContent = `Registrar venda — fabricação #${m.numero}`;
    $('venda-mochila-texto').textContent = 'Fabricação concluída. Confira os dados e registre a venda.';
    $('venda-mochila-tipo').textContent = m.com_parceria ? '🤝 Parceria' : '🛣️ Pista';
    $('venda-mochila-cliente').textContent = m.com_parceria ? (m.parceria_nome || '— (escolha abaixo)') : (m.nome || '— (não informado)');
    $('venda-mochila-parceria-bloco').hidden = !precisaParceria;
    $('venda-mochila-parceria').innerHTML = '<option value="">Selecione o parceiro…</option>'
      + parcerias.map((p) => `<option value="${esc(p.id)}">${esc(p.nome)}</option>`).join('');
    const prod = produtos.find((x) => x.id === m.produto_id);
    $('venda-mochila-itens').innerHTML = `<li><span>${prod ? BD.iconeProduto(prod, 'chip-img') : '🖨️'} ${esc(m.produto_nome || 'Produto')} x${num(m.quantidade)}</span><span>${preco != null ? BD.formatarValor(preco * m.quantidade) : '—'}</span></li>`;
    mostrarVendaTotal(preco != null ? preco * m.quantidade : null);
    $('venda-mochila-erro').hidden = true;
    $('venda-mochila-ok').disabled = false;
    $('venda-mochila-ok').textContent = '✅ Registrar venda';
    $('venda-mochila-botoes').hidden = false;
    $('venda-mochila-sucesso').hidden = true;
    $('venda-mochila-icone').hidden = true;
    definirVendaPrint(null);
    $('fab-print-status').hidden = true;
    $('fab-print-area').hidden = !printsAtivo;
    modalVenda.classList.remove('registrada');
    BD.abrirModal(modalVenda, precisaParceria ? $('venda-mochila-parceria') : $('venda-mochila-ok'));
  }
  $('venda-mochila-ok').addEventListener('click', async () => {
    const botao = $('venda-mochila-ok');
    const m = vendendo;
    if (botao.disabled || !m) return;
    const parceria = $('venda-mochila-parceria').value || null;
    const erro = (t) => { $('venda-mochila-erro').textContent = t; $('venda-mochila-erro').hidden = false; };
    if (m.com_parceria && !m.parceria_id && !parceria) return erro('Selecione o parceiro (cliente da venda).');
    botao.disabled = true;
    botao.textContent = '⏳ Registrando…';
    const { data, error } = await db.rpc('registrar_venda_fabricacao', { p_id: m.id, p_parceria_id: parceria });
    botao.disabled = false;
    botao.textContent = '✅ Registrar venda';
    if (error) return erro(`Não foi possível registrar a venda: ${BD.mensagemErro(error)}`);
    modalVenda.classList.add('registrada');
    $('venda-mochila-icone').hidden = false;
    $('venda-mochila-titulo').textContent = 'Venda registrada!';
    $('venda-mochila-texto').textContent = 'Venda salva e enviada para o Discord.';
    mostrarVendaTotal(data.total);
    $('venda-mochila-detalhe').textContent = `Venda #${data.numero} · fabricação #${m.numero} · sua comissão ${BD.formatarValor(data.comissao)}`;
    $('venda-mochila-botoes').hidden = true;
    $('venda-mochila-sucesso').hidden = false;
    $('venda-mochila-fechar').focus();
    $('fab-print-area').hidden = true;
    const print = vendaPrint;
    if (print) BD.enviarPrint(data.id, print, $('fab-print-status'));
    carregar();
  });
  // Valor a depositar no painel (o total da venda), com copiar, como na lavagem.
  let vendaTotal = null;
  function mostrarVendaTotal(valor) {
    vendaTotal = valor == null ? null : Math.round(Number(valor));
    $('venda-mochila-total').textContent = vendaTotal == null ? '—' : BD.formatarValor(vendaTotal);
    $('venda-mochila-org').textContent = vendaTotal == null ? '—' : BD.formatarValor(vendaTotal);
    $('venda-mochila-copiar').textContent = '📋 Copiar';
    $('venda-mochila-copiar').disabled = vendaTotal == null;
  }
  $('venda-mochila-copiar').addEventListener('click', () => {
    if (vendaTotal == null) return;
    BD.copiar(String(vendaTotal)).then(() => { $('venda-mochila-copiar').textContent = '✅ Copiado!'; });
  });
  const fecharVenda = () => { BD.fecharModal(modalVenda); vendendo = null; definirVendaPrint(null); };
  document.addEventListener('paste', (e) => {
    if (modalVenda.hidden || $('fab-print-area').hidden) return;
    const item = [...(e.clipboardData?.items || [])].find((i) => i.type.startsWith('image/'));
    if (!item) return;
    e.preventDefault();
    receberVendaPrint(item.getAsFile());
  });
  $('fab-print-colar').addEventListener('click', () => $('fab-print-arquivo').click());
  $('fab-print-colar').addEventListener('keydown', (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); $('fab-print-arquivo').click(); } });
  $('fab-print-arquivo').addEventListener('change', (e) => { if (e.target.files[0]) receberVendaPrint(e.target.files[0]); e.target.value = ''; });
  $('fab-print-remover').addEventListener('click', () => definirVendaPrint(null));
  $('venda-mochila-depois').addEventListener('click', () => {
    const m = vendendo;
    fecharVenda();
    if (m) BD.toast(`Pedido #${m.numero} concluído sem venda. Registre depois pelo histórico (🧾 Registrar venda).`, 'ok');
  });
  $('venda-mochila-fechar').addEventListener('click', fecharVenda);
  modalVenda.addEventListener('click', (e) => { if (e.target === modalVenda && modalVenda.classList.contains('registrada')) fecharVenda(); });
  $('venda-mochila-parceria').addEventListener('change', (e) => {
    $('venda-mochila-erro').hidden = true;
    $('venda-mochila-cliente').textContent = e.target.value ? e.target.selectedOptions[0].textContent : '— (escolha abaixo)';
  });

  async function carregarCatalogo() {
    const [pr, pa] = await Promise.all([
      db.from('produtos').select('id, nome, icone, imagem, categoria, permite_parceria, preco_sem_parceria, preco_com_parceria'),
      db.from('parcerias').select('id, nome').eq('ativo', true).order('nome'),
    ]);
    produtos = pr.data || [];
    parcerias = pa.data || [];
  }

  // Chamado pela página depois do login (lavagens.js).
  BD.iniciarMochilas = async function (p) {
    db.rpc('prints_ativo').then(({ data }) => { printsAtivo = !!data; });
    perfil = p;
    $('mochilas-novo').hidden = !pode('agendar_mochila') || !pode('ver_calculadora');
    mostrarSetor(BD.lerSalvo('fabricacao-setor') === 'mochilas' ? 'mochilas' : 'lavagem');
    await Promise.all([carregarConfig(), carregarCatalogo()]);
    carregar();
  };
})();
