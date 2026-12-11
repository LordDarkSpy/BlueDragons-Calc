// Fabricação de mochilas (página Fabricação, aba 🎒 Mochilas): fila de pedidos nas impressoras 3D.
// Cada mochila gasta os materiais do banco (10 Fio, 10 Tecido, 2 Filamento); cada impressora faz até o máximo por vez,
// numa rodada (segundos da Gestão). Pedido acima do máximo vira lotes, um por impressora livre, em paralelo.
(function () {
  const { db, esc } = BD;
  const $ = (id) => document.getElementById(id);
  if (!db) return;

  let perfil = null;
  let cfg = { impressoras: 1, maximo: 5, segundos: 5, materiais: [] };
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
  const lotesDe = (qtd) => Math.max(1, Math.ceil(Number(qtd || 0) / cfg.maximo));
  // Duração (s): rodadas de `segundos`; em cada rodada, até `impressoras` lotes ao mesmo tempo.
  function duracao(segundos, lotes, impressoras) {
    const l = Math.max(1, Number(lotes) || 1);
    const i = Math.max(1, Math.min(Number(impressoras) || 1, l));
    return (Number(segundos) || 0) * Math.ceil(l / i);
  }
  const materiaisDe = (qtd) => cfg.materiais.map((m) => ({ material: m.material, quantidade: Number(m.quantidade) * qtd }));
  const materiaisTexto = (lista) => (lista || []).map((m) => `${num(m.quantidade)} ${esc(m.material)}`).join(' · ');
  function tempoTexto(seg) {
    const s = Math.max(0, Math.ceil(seg));
    return s < 60 ? `${s} s` : BD.tempoTexto(s / 60);
  }

  // ---------------------------------------------------------------- previsão
  const impressorasLivres = () => cfg.impressoras - ativas.filter((m) => m.status === 'fabricando').reduce((s, m) => s + (Number(m.impressoras) || 1), 0);
  function previsoes() {
    const agora = Date.now();
    const livreEm = Array(cfg.impressoras).fill(agora);
    const mapa = {};
    const ocupar = (n, ate, desde) => {
      for (let i = 0; i < livreEm.length && n > 0; i++) if (livreEm[i] <= desde) { livreEm[i] = ate; n--; }
    };
    ativas.filter((m) => m.status === 'fabricando').forEach((m) => {
      const inicio = new Date(m.iniciada_em).getTime();
      const fim = inicio + duracao(m.segundos, m.lotes, m.impressoras) * 1000;
      mapa[m.id] = { inicio, fim, impressoras: Number(m.impressoras) || 1 };
      ocupar(Number(m.impressoras) || 1, Math.max(agora, fim), agora);
    });
    ativas.filter((m) => m.status === 'fila').forEach((m) => {
      const inicio = Math.min(...livreEm);
      const imp = Math.min(Number(m.lotes) || 1, livreEm.filter((t) => t <= inicio).length);
      const fim = inicio + duracao(m.segundos, m.lotes, imp) * 1000;
      mapa[m.id] = { inicio, fim, impressoras: imp };
      ocupar(imp, fim, inicio);
    });
    return { mapa, vazia: Math.max(...livreEm), agora };
  }

  // ---------------------------------------------------------------- render

  function botao(acao, id, texto, classe = 'botao', extra = '') {
    return `<button type="button" class="${classe} botao-pequeno" data-mochila-acao="${acao}" data-id="${esc(id)}"${extra}>${texto}</button>`;
  }

  function acoes(m, i, lista) {
    if (!pode('gerenciar_mochilas')) return '';
    const b = [];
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
    if (m.status === 'concluida') b.push(botao('voltar', m.id, '↩️ Desfazer conclusão'));
    if (m.status === 'cancelada') b.push(botao('reabrir', m.id, '♻️ Reabrir (volta ao fim da fila)'));
    return `<div class="lavagem-acoes">${b.join('')}</div>`;
  }

  function cartao(m, i, lista, prev) {
    const [icone, etapa, cor] = ETAPAS[m.status] || ['', m.status, ''];
    const p = prev && prev.mapa[m.id];
    const lotes = Number(m.lotes) || 1;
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
            <strong>🎒 ${plural(m.quantidade, 'mochila', 'mochilas')}</strong> <span class="dica">#${m.numero}</span>
            ${m.nome ? `<div class="lavagem-dados">Para: ${esc(m.nome)}</div>` : ''}
          </div>
          <div class="lavagem-etiquetas"><span class="etiqueta ${cor}">${icone} ${etapa}</span></div>
        </div>
        <ul class="lavagem-valores">
          <li><span>🧵 Materiais</span><strong>${materiaisTexto(m.materiais)}</strong></li>
        </ul>
        <p class="lavagem-tempo">${tempo}</p>
        ${m.observacao ? `<p class="dica">📝 ${esc(m.observacao)}</p>` : ''}
        <p class="dica">Agendado por ${esc(m.criado_por_nome || '—')} em ${esc(BD.dataHoraBR(m.criado_em))}${m.atualizado_por ? ` · última ação: ${esc(m.atualizado_por)}` : ''}</p>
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
    $('mochila-kpi-impressoras').textContent = `${livres} de ${cfg.impressoras} impressora${cfg.impressoras > 1 ? 's' : ''} livre${livres === 1 ? '' : 's'}`;
    const livreEm = (prev.vazia - prev.agora) / 1000;
    $('mochila-kpi-tempo').textContent = livreEm >= 1 ? tempoTexto(livreEm) : 'agora';
    $('mochila-kpi-tempo-hora').textContent = livreEm >= 1 ? `~${hora(prev.vazia)}` : '';
    const inicioHoje = new Date(); inicioHoje.setHours(0, 0, 0, 0);
    const hoje = historico.filter((m) => m.status === 'concluida' && new Date(m.concluida_em) >= inicioHoje);
    const qtdHoje = soma(hoje);
    $('mochila-kpi-hoje').textContent = num(qtdHoje);
    $('mochila-kpi-hoje-materiais').textContent = qtdHoje ? materiaisDe(qtdHoje).map((m) => `${num(m.quantidade)} ${m.material}`).join(' · ') : '';

    // Na aba do setor: quantos pedidos estão na fila ou fabricando.
    const contador = $('setor-mochilas-contador');
    contador.hidden = !ativas.length;
    contador.textContent = ativas.length ? String(ativas.length) : '';
  }

  function textoRegra() {
    const por = cfg.materiais.map((m) => `${num(m.quantidade)} ${m.material}`).join(', ');
    $('mochilas-regra').textContent = `Cada mochila gasta ${por}. ${plural(cfg.impressoras, 'impressora 3D', 'impressoras 3D')}, `
      + `até ${plural(cfg.maximo, 'mochila', 'mochilas')} por impressora a cada ${tempoTexto(cfg.segundos)}. `
      + 'Acima do máximo, o pedido é dividido em lotes e usa mais impressoras (as da aba Gestão do painel).';
  }

  // ---------------------------------------------------------------- dados

  async function carregarConfig() {
    const { data } = await db.rpc('fabricacao_config');
    if (data) {
      cfg = {
        impressoras: Math.max(1, Number(data.impressoras) || 1),
        maximo: Math.max(1, Number(data.maximo) || 5),
        segundos: Math.max(1, Number(data.segundos) || 5),
        materiais: Array.isArray(data.materiais) ? data.materiais : [],
      };
    }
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
    if (acao === 'cancelar') {
      cancelando = m;
      $('cancelar-mochila-info').textContent = `#${m.numero} — ${plural(m.quantidade, 'mochila', 'mochilas')}${m.nome ? ' para ' + m.nome : ''}`;
      $('cancelar-mochila-motivo').value = '';
      $('cancelar-mochila-erro').hidden = true;
      return BD.abrirModal($('modal-cancelar-mochila'), $('cancelar-mochila-motivo'));
    }
    const ok = await executar(acao, m.id);
    if (ok && acao === 'concluir') BD.toast(`✅ ${plural(m.quantidade, 'mochila pronta', 'mochilas prontas')} (pedido #${m.numero}).`, 'ok');
  });

  // Formulário: novo pedido (agendar_mochila) ou edição de um na fila (gerenciar_mochilas).
  function atualizarPrevia() {
    const qtd = Math.floor(Number($('mochila-quantidade').value) || 0);
    if (qtd < 1) { $('mochila-previa').innerHTML = ''; return; }
    const lotes = lotesDe(qtd);
    const imp = Math.min(lotes, cfg.impressoras);
    $('mochila-previa').innerHTML = `
      <li><span>🧵 Materiais</span><strong>${materiaisTexto(materiaisDe(qtd))}</strong></li>
      <li><span>🖨️ ${plural(lotes, 'lote', 'lotes')} (até ${num(cfg.maximo)} por impressora)</span><span>${plural(imp, 'impressora', 'impressoras')}</span></li>
      <li><span>⏱ Tempo (com as impressoras livres)</span><strong>${tempoTexto(duracao(cfg.segundos, lotes, imp))}</strong></li>`;
  }

  function abrirForm(m) {
    editando = m || null;
    $('mochila-titulo').textContent = m ? `✏️ Editar pedido #${m.numero}` : '🎒 Fabricar mochilas';
    $('mochila-salvar').textContent = m ? '💾 Salvar' : '🎒 Adicionar à fila';
    $('mochila-quantidade').value = m ? m.quantidade : '';
    $('mochila-nome').value = m ? m.nome || '' : '';
    $('mochila-observacao').value = m ? m.observacao || '' : '';
    $('mochila-erro').hidden = true;
    $('mochila-salvar').disabled = false;
    atualizarPrevia();
    BD.abrirModal($('modal-mochila'), $('mochila-quantidade'));
  }

  $('mochila-quantidade').addEventListener('input', atualizarPrevia);
  $('mochilas-novo').addEventListener('click', () => abrirForm(null));
  $('mochila-voltar').addEventListener('click', () => BD.fecharModal($('modal-mochila')));
  $('modal-mochila').addEventListener('click', (e) => { if (e.target === e.currentTarget) BD.fecharModal(e.currentTarget); });

  $('form-mochila').addEventListener('submit', async (e) => {
    e.preventDefault();
    const erro = (t) => { $('mochila-erro').textContent = t; $('mochila-erro').hidden = false; };
    const qtd = Number($('mochila-quantidade').value);
    if (!(Number.isInteger(qtd) && qtd >= 1 && qtd <= 100000)) return erro('Informe a quantidade de mochilas (1 a 100.000).');
    const botao = $('mochila-salvar');
    botao.disabled = true;
    const { data, error } = await db.rpc('salvar_mochila', {
      p_id: editando ? editando.id : null,
      p_quantidade: qtd,
      p_nome: $('mochila-nome').value.trim() || null,
      p_observacao: $('mochila-observacao').value.trim() || null,
    });
    botao.disabled = false;
    if (error) return erro(BD.mensagemErro(error));
    BD.fecharModal($('modal-mochila'));
    BD.toast(editando ? `Pedido #${data.numero} salvo.` : `🎒 Pedido #${data.numero} na fila: ${plural(qtd, 'mochila', 'mochilas')}.`, 'ok');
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

  // Chamado pela página depois do login (lavagens.js).
  BD.iniciarMochilas = async function (p) {
    perfil = p;
    $('mochilas-novo').hidden = !pode('agendar_mochila');
    mostrarSetor(BD.lerSalvo('fabricacao-setor') === 'mochilas' ? 'mochilas' : 'lavagem');
    await carregarConfig();
    carregar();
  };
})();
