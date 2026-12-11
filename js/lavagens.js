(function () {
  const { db, esc, formatarValor } = BD;
  const $ = (id) => document.getElementById(id);

  if (!db) {
    BD.mostrarErroConfig($('principal'));
    return;
  }

  let perfil = null;
  let servicos = [];
  let parcerias = [];
  let ativas = [];
  let historico = [];
  let ocupado = false;
  let lavagemCancelando = null;
  const pode = (p) => BD.pode(perfil, p);
  const pctComissao = () => (perfil && perfil.percentual_comissao != null ? Number(perfil.percentual_comissao) : null);

  const ETAPAS = {
    fila: ['⏳', 'Na fila', 'pendente'],
    lavando: ['🫧', 'Lavando', 'parceria'],
    secando: ['🚗', 'Secando (rota)', 'parceria'],
    concluida: ['✅', 'Concluída', 'ativo'],
    cancelada: ['✖', 'Cancelada', 'inativo'],
  };

  const hora = (ms) => new Date(ms).toLocaleTimeString('pt-BR', { hour: '2-digit', minute: '2-digit' });
  const minutosDe = (l) => (Number(l.minutos) > 0 ? Number(l.minutos) : 0);

  // ---------------------------------------------------------------- previsão
  // Uma lavagem por vez: a fila começa quando as que estão lavando terminam, na ordem da fila.
  function previsoes() {
    const agora = Date.now();
    let livre = agora;
    const mapa = {};
    ativas.filter((l) => l.status === 'lavando').forEach((l) => {
      const fim = new Date(l.iniciada_em).getTime() + minutosDe(l) * 60000;
      mapa[l.id] = { inicio: new Date(l.iniciada_em).getTime(), fim };
      livre = Math.max(livre, fim);
    });
    ativas.filter((l) => l.status === 'fila').forEach((l) => {
      mapa[l.id] = { inicio: livre, fim: livre + minutosDe(l) * 60000 };
      livre = mapa[l.id].fim;
    });
    return { mapa, livre, agora };
  }

  // ---------------------------------------------------------------- render

  function botao(acao, id, texto, classe = 'botao', extra = '') {
    return `<button type="button" class="${classe} botao-pequeno" data-acao="${acao}" data-id="${esc(id)}"${extra}>${texto}</button>`;
  }

  function copiavel(texto, rotulo) {
    return `<button type="button" class="botao-link lavagem-copiar" data-copiar="${esc(texto)}" title="Copiar ${esc(rotulo)}">${esc(texto)} 📋</button>`;
  }

  function acoes(l, i, fila) {
    if (!pode('gerenciar_lavagens')) return '';
    const b = [];
    if (l.status === 'fila') {
      b.push(botao('subir', l.id, '⬆️', 'botao', i === 0 ? ' disabled title="Já é a primeira"' : ' title="Subir na fila"'));
      b.push(botao('descer', l.id, '⬇️', 'botao', i === fila.length - 1 ? ' disabled title="Já é a última"' : ' title="Descer na fila"'));
      b.push(botao('iniciar', l.id, '▶️ Iniciar lavagem', 'botao-primario'));
    }
    if (l.status === 'lavando') {
      b.push(botao('secar', l.id, '🚗 Mandar para a secagem', 'botao-primario'));
      b.push(botao('concluir', l.id, '✅ Concluir'));
      b.push(botao('voltar', l.id, '↩️ Voltar para a fila'));
    }
    if (l.status === 'secando') {
      b.push(botao('concluir', l.id, '✅ Concluir (dinheiro entregue)', 'botao-primario'));
      b.push(botao('voltar', l.id, '↩️ Voltar para a lavagem'));
    }
    if (['fila', 'lavando', 'secando'].includes(l.status)) {
      b.push(botao('editar', l.id, '✏️ Editar'));
      b.push(botao('cancelar', l.id, '✖ Cancelar', 'botao-perigo'));
    }
    if (l.status === 'concluida') b.push(botao('voltar', l.id, '↩️ Desfazer conclusão'));
    if (l.status === 'cancelada') b.push(botao('reabrir', l.id, '♻️ Reabrir (volta ao fim da fila)'));
    return `<div class="lavagem-acoes">${b.join('')}</div>`;
  }

  function cartao(l, i, lista, prev) {
    const [icone, etapa, cor] = ETAPAS[l.status] || ['', l.status, ''];
    const p = prev && prev.mapa[l.id];
    const min = minutosDe(l);
    let tempo = '';
    if (l.status === 'fila' && p) {
      tempo = min
        ? `⏱ ${BD.tempoTexto(min)} · começa ${p.inicio <= prev.agora + 30000 ? 'agora' : `em ~${BD.tempoTexto((p.inicio - prev.agora) / 60000)} (${hora(p.inicio)})`} · pronta ~${hora(p.fim)}`
        : '⏱ sem tempo no cadastro do serviço';
    } else if (l.status === 'lavando' && p) {
      const pct = min ? Math.min(100, Math.max(0, ((prev.agora - p.inicio) / (min * 60000)) * 100)) : 100;
      const falta = (p.fim - prev.agora) / 60000;
      tempo = `<div class="lavagem-progresso" aria-hidden="true"><span style="width:${pct.toFixed(1)}%"></span></div>`
        + (min && falta > 0
          ? `⏱ faltam ~${BD.tempoTexto(falta)} (pronta ~${hora(p.fim)}) · começou ${hora(p.inicio)}`
          : `✅ tempo da lavagem concluído${min ? ` às ${hora(p.fim)}` : ''}: mandar para a secagem`);
    } else if (l.status === 'secando') {
      tempo = `🚗 na rota de secagem desde ${hora(new Date(l.secagem_em).getTime())}`;
    } else if (l.status === 'concluida') {
      tempo = `✅ concluída em ${BD.dataHoraBR(l.concluida_em)}`;
    } else if (l.status === 'cancelada') {
      tempo = `✖ cancelada em ${BD.dataHoraBR(l.cancelada_em)}${l.cancelada_motivo ? ': ' + esc(l.cancelada_motivo) : ''}`;
    }
    const tipo = l.com_parceria
      ? `<span class="etiqueta parceria">🤝 Parceria${l.parceria_nome ? ' — ' + esc(l.parceria_nome) : ''}</span>`
      : '<span class="etiqueta sem-valor">🛣️ Pista</span>';
    const pct = (v) => String(Number(v || 0)).replace('.', ',') + '%';
    return `
      <article class="lavagem-item lavagem-${esc(l.status)}">
        <div class="lavagem-topo">
          ${l.status === 'fila' ? `<span class="lavagem-posicao">${i + 1}º</span>` : ''}
          <div class="lavagem-cliente">
            <strong>${esc(l.nome)}</strong> <span class="dica">#${l.numero}</span>
            <div class="lavagem-dados">🆔 ${copiavel(l.id_cliente, 'ID')} · 📞 ${copiavel(l.contato, 'contato')}</div>
          </div>
          <div class="lavagem-etiquetas"><span class="etiqueta ${cor}">${icone} ${etapa}</span>${tipo}</div>
        </div>
        <ul class="lavagem-valores">
          <li><span>Valor a lavar</span><strong>${formatarValor(l.valor)}</strong></li>
          <li><span>Lavagem ${pct(l.taxa_lavagem)}${Number(l.valor_secagem) ? ` · secagem ${pct(l.taxa_secagem)}` : ''}</span><span>− ${formatarValor(Number(l.valor_lavagem) + Number(l.valor_secagem || 0))}</span></li>
          <li><span>🏢 Organização (taxa − custos)</span><span>${formatarValor(l.valor_organizacao)}</span></li>
          ${l.valor_painel != null ? `<li><span>🎯 Comissão (${String(Math.round(Number(l.percentual_comissao) * 1000) / 10).replace('.', ',')}%)</span><span>${formatarValor(l.comissao)}</span></li>
          <li class="lavagem-painel"><span>🏦 Depositar no painel</span><strong>${formatarValor(l.valor_painel)}</strong>
            <button type="button" class="botao botao-pequeno" data-copiar="${esc(Math.round(Number(l.valor_painel) * 100) / 100)}">📋</button></li>` : ''}
          <li class="lavagem-devolver"><span>💵 Devolver ao cliente (taxa ${pct(l.taxa_cliente)})</span>
            <strong>${formatarValor(l.valor_cliente)}</strong>
            <button type="button" class="botao botao-pequeno" data-copiar="${esc(Math.round(Number(l.valor_cliente) * 100) / 100)}">📋</button></li>
        </ul>
        <p class="lavagem-tempo">${tempo}</p>
        ${l.observacao ? `<p class="dica">📝 ${esc(l.observacao)}</p>` : ''}
        <p class="dica">${esc(l.produto_nome)} · agendada por ${esc(l.criado_por_nome || '—')} em ${esc(BD.dataHoraBR(l.criado_em))}${l.venda_numero ? ` · 🧾 venda #${l.venda_numero}` : ''}${l.atualizado_por ? ` · última ação: ${esc(l.atualizado_por)}` : ''}</p>
        ${acoes(l, i, lista)}
      </article>`;
  }

  function renderizar() {
    const prev = previsoes();
    const fila = ativas.filter((l) => l.status === 'fila');
    const andamento = ativas.filter((l) => l.status !== 'fila');
    $('lavagens-andamento').innerHTML = andamento.length
      ? andamento.map((l, i) => cartao(l, i, andamento, prev)).join('')
      : '<p class="vazio">Nenhuma lavagem em andamento.</p>';
    $('lavagens-fila').innerHTML = fila.length
      ? fila.map((l, i) => cartao(l, i, fila, prev)).join('')
      : '<p class="vazio">A fila está vazia. 🐉</p>';
    $('lavagens-historico').innerHTML = historico.length
      ? historico.map((l, i) => cartao(l, i, historico, null)).join('')
      : '<p class="vazio">Nenhuma lavagem concluída ou cancelada no período.</p>';

    const soma = (lista, campo) => lista.reduce((s, l) => s + Number(l[campo] || 0), 0);
    $('kpi-fila').textContent = fila.length;
    $('kpi-fila-valor').textContent = fila.length ? formatarValor(soma(fila, 'valor')) : '';
    $('kpi-andamento').textContent = andamento.length;
    const lavando = andamento.filter((l) => l.status === 'lavando').length;
    $('kpi-andamento-detalhe').textContent = andamento.length ? `${lavando} lavando · ${andamento.length - lavando} secando` : '';
    const livreEm = (prev.livre - prev.agora) / 60000;
    $('kpi-tempo').textContent = livreEm > 0.01 ? BD.tempoTexto(livreEm) : 'agora';
    $('kpi-tempo-hora').textContent = livreEm > 0.01 ? `~${hora(prev.livre)}` : '';
    const inicioHoje = new Date(); inicioHoje.setHours(0, 0, 0, 0);
    const hoje = historico.filter((l) => l.status === 'concluida' && new Date(l.concluida_em) >= inicioHoje);
    $('kpi-hoje').textContent = hoje.length;
    $('kpi-hoje-valor').textContent = hoje.length ? `${formatarValor(soma(hoje, 'valor'))} lavados · painel ${formatarValor(soma(hoje, 'valor_painel'))}` : '';
  }

  // ---------------------------------------------------------------- dados

  function mostrarErroLista(error) {
    ['lavagens-andamento', 'lavagens-fila', 'lavagens-historico'].forEach((id) => {
      $(id).innerHTML = `<p class="status erro">${esc(BD.mensagemErro(error))}</p>`;
    });
  }

  async function carregar() {
    const dias = Number(document.querySelector('input[name="historico"]:checked').value);
    const desde = new Date();
    desde.setHours(0, 0, 0, 0);
    desde.setDate(desde.getDate() - (dias - 1));
    const iso = desde.toISOString();
    const [resAtivas, resHist] = await Promise.all([
      db.from('lavagens').select('*').in('status', ['fila', 'lavando', 'secando']).order('posicao'),
      db.from('lavagens').select('*').in('status', ['concluida', 'cancelada'])
        .or(`concluida_em.gte.${iso},cancelada_em.gte.${iso}`).order('atualizado_em', { ascending: false, nullsFirst: false }).limit(200),
    ]);
    const erro = resAtivas.error || resHist.error;
    if (erro) return mostrarErroLista(erro);
    // Em andamento: quem começou antes vem primeiro.
    ativas = resAtivas.data.sort((a, b) => (a.status === 'fila') - (b.status === 'fila')
      || (a.status === 'fila' ? a.posicao - b.posicao : String(a.iniciada_em).localeCompare(String(b.iniciada_em))));
    historico = resHist.data;
    $('lavagens-atualizado').textContent = `Atualizado às ${new Date().toLocaleTimeString('pt-BR')}`;
    renderizar();
  }

  async function carregarCatalogo() {
    const [resServ, resParc] = await Promise.all([
      db.from('produtos').select('id, nome, ativo, servico, permite_parceria, taxa_maquina, taxa_secagem, taxa_pista, taxa_parceria, minutos_por_10mil')
        .eq('servico', true).order('ordem').order('nome'),
      db.from('parcerias').select('id, nome').eq('ativo', true).order('nome'),
    ]);
    servicos = resServ.data || [];
    parcerias = resParc.data || [];
  }

  // ---------------------------------------------------------------- ações

  async function executar(acao, id, motivo) {
    if (ocupado) return;
    ocupado = true;
    document.querySelectorAll('[data-acao]').forEach((b) => { b.disabled = true; });
    const { error } = await db.rpc('lavagem_acao', { p_id: id, p_acao: acao, p_motivo: motivo || null });
    ocupado = false;
    if (error) {
      BD.toast(BD.mensagemErro(error), 'erro');
      renderizar();
      return false;
    }
    await carregar();
    return true;
  }

  const todas = () => ativas.concat(historico);

  document.addEventListener('click', async (e) => {
    const copiar = e.target.closest('[data-copiar]');
    if (copiar) {
      BD.copiar(copiar.dataset.copiar).then(() => BD.toast('📋 Copiado!', 'ok'), () => BD.toast('Não foi possível copiar.', 'erro'));
      return;
    }
    const b = e.target.closest('[data-acao]');
    if (!b) return;
    const l = todas().find((x) => x.id === b.dataset.id);
    if (!l) return;
    if (b.dataset.acao === 'editar') {
      return BD.formLavagem({ servicos, parcerias, lavagem: l, aoSalvar: carregar, pctComissao: pctComissao() });
    }
    if (b.dataset.acao === 'cancelar') {
      lavagemCancelando = l;
      $('cancelar-lavagem-info').textContent = `#${l.numero} — ${l.nome} · ${formatarValor(l.valor)}`;
      $('cancelar-lavagem-motivo').value = '';
      $('cancelar-lavagem-erro').hidden = true;
      return BD.abrirModal($('modal-cancelar-lavagem'), $('cancelar-lavagem-motivo'));
    }
    const ok = await executar(b.dataset.acao, l.id);
    if (ok && b.dataset.acao === 'concluir') BD.toast(`✅ Lavagem #${l.numero} concluída: devolver ${formatarValor(l.valor_cliente)} a ${l.nome}.`, 'ok');
  });

  $('form-cancelar-lavagem').addEventListener('submit', async (e) => {
    e.preventDefault();
    const motivo = $('cancelar-lavagem-motivo').value.trim();
    if (motivo.length < 3) {
      $('cancelar-lavagem-erro').textContent = 'Informe o motivo do cancelamento.';
      $('cancelar-lavagem-erro').hidden = false;
      return;
    }
    const { error } = await db.rpc('lavagem_acao', { p_id: lavagemCancelando.id, p_acao: 'cancelar', p_motivo: motivo });
    if (error) {
      $('cancelar-lavagem-erro').textContent = BD.mensagemErro(error);
      $('cancelar-lavagem-erro').hidden = false;
      return;
    }
    BD.fecharModal($('modal-cancelar-lavagem'));
    carregar();
  });
  $('cancelar-lavagem-voltar').addEventListener('click', () => BD.fecharModal($('modal-cancelar-lavagem')));
  $('modal-cancelar-lavagem').addEventListener('click', (e) => { if (e.target === e.currentTarget) BD.fecharModal(e.currentTarget); });

  $('lavagens-atualizar').addEventListener('click', carregar);
  $('lavagens-agendar').addEventListener('click', async () => {
    if (!servicos.length) await carregarCatalogo();
    BD.formLavagem({ servicos, parcerias, inicial: {}, aoSalvar: carregar, pctComissao: pctComissao() });
  });
  document.querySelectorAll('input[name="historico"]').forEach((r) => r.addEventListener('change', carregar));

  // Recalcula os tempos a cada 15 s e busca a fila de novo a cada 30 s (com a aba visível).
  setInterval(() => { if (!document.hidden && ativas.length && !ocupado) renderizar(); }, 15000);
  setInterval(() => {
    if (!document.hidden && !ocupado && document.querySelector('.modal-fundo:not([hidden])') === null) carregar();
  }, 30000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden && perfil) carregar(); });

  // ---------------------------------------------------------------- login

  function mostrarLogin(texto, erro) {
    $('lavagens-app').hidden = true;
    $('lavagens-login').hidden = false;
    $('lavagens-login-texto').textContent = texto;
    $('lavagens-login-erro').hidden = !erro;
    $('lavagens-login-erro').textContent = erro || '';
  }

  $('lavagens-entrar').addEventListener('click', async (e) => {
    const b = e.currentTarget;
    const { data: { session } } = await db.auth.getSession();
    if (session) await BD.sair(); // "entrar com outra conta"
    b.disabled = true;
    b.textContent = '⏳ Abrindo o Discord…';
    try {
      await BD.entrarComDiscord();
    } catch (erro) {
      b.disabled = false;
      b.textContent = 'Entrar com Discord';
      mostrarLogin('Entre com a sua conta do Discord para ver a fila de lavagem.', BD.mensagemErro(erro));
    }
  });

  async function iniciar() {
    const erroLogin = BD.erroDoLogin();
    let p;
    try {
      p = await BD.perfil();
    } catch (erro) {
      return mostrarLogin('Entre com a sua conta do Discord para ver a fila de lavagem.', BD.mensagemErro(erro));
    }
    if (!p) return mostrarLogin('Entre com a sua conta do Discord para ver a fila de lavagem.', erroLogin && 'O Discord não completou o login: ' + erroLogin);
    if (!p.cadastrado && !p.admin) {
      $('lavagens-entrar').textContent = 'Entrar com outra conta';
      return mostrarLogin(p.solicitacao && p.solicitacao.status === 'pendente' ? 'Seu pedido de cadastro está aguardando a aprovação da liderança.' : 'Sua conta do Discord ainda não tem cadastro. Peça o acesso na calculadora (página inicial).');
    }
    BD.ajustarLinksTopo(p);
    if (!BD.pode(p, 'ver_lavagens')) {
      $('lavagens-entrar').textContent = 'Entrar com outra conta';
      return mostrarLogin('O seu perfil não tem acesso à fila de lavagem. Peça à liderança para ajustar o seu perfil.');
    }
    perfil = p;
    $('lavagens-login').hidden = true;
    $('lavagens-app').hidden = false;
    $('lavagens-agendar').hidden = !pode('agendar_lavagem');
    await carregarCatalogo();
    carregar();
    BD.novidades(p);
  }

  iniciar();
})();
