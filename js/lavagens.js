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
  // Cada máquina tem os seus valores (Gestão). Mesma conta do Discord: cada lavagem em andamento ocupa as suas máquinas
  // até o fim ("minutos" já é a duração com elas); cada uma da fila, na ordem, começa quando a primeira máquina fica
  // livre e é dividida entre as livres nesse momento (plano por máquina).
  const lotesDe = (l) => Number(l.lotes) || 1;
  const emAndamento = (l) => l.status === 'lavando' || l.status === 'secando';
  const maquinasCadastro = () => BD.configLavagemAtual().lista;
  function maquinasLivres() {
    const ocupadas = new Set(ativas.filter(emAndamento).flatMap((l) => l.maquinas_ids || []));
    return maquinasCadastro().filter((m) => !ocupadas.has(m.id)).length;
  }
  function previsoes() {
    const agora = Date.now();
    const maquinas = maquinasCadastro();
    const livreEm = Object.fromEntries(maquinas.map((m) => [m.id, agora]));
    const mapa = {};
    ativas.filter(emAndamento).forEach((l) => {
      const inicio = new Date(l.iniciada_em).getTime();
      const fim = inicio + minutosDe(l) * 60000;
      mapa[l.id] = { inicio, fim, maquinas: Number(l.maquinas) || (l.maquinas_ids || []).length || 1 };
      (l.maquinas_ids || []).forEach((id) => { if (id in livreEm) livreEm[id] = Math.max(agora, fim); });
    });
    ativas.filter((l) => l.status === 'fila').forEach((l) => {
      if (!maquinas.length) return;
      const inicio = Math.min(...Object.values(livreEm));
      const plano = BD.planoLavagem(l.valor, maquinas.filter((m) => livreEm[m.id] <= inicio));
      const fim = inicio + plano.duracao * 60000;
      mapa[l.id] = { inicio, fim, maquinas: plano.maquinas.length, lotes: plano.lotes };
      plano.maquinas.forEach((m) => { livreEm[m.id] = fim; });
    });
    const tempos = Object.values(livreEm);
    return { mapa, livre: tempos.length ? Math.min(...tempos) : agora, vazia: tempos.length ? Math.max(...tempos) : agora, agora };
  }

  // ---------------------------------------------------------------- render

  function botao(acao, id, texto, classe = 'botao', extra = '') {
    return `<button type="button" class="${classe} botao-pequeno" data-acao="${acao}" data-id="${esc(id)}"${extra}>${texto}</button>`;
  }

  function copiavel(texto, rotulo) {
    return `<button type="button" class="botao-link lavagem-copiar" data-copiar="${esc(texto)}" title="Copiar ${esc(rotulo)}">${esc(texto)} 📋</button>`;
  }

  function acoes(l, i, fila) {
    const b = [];
    // Concluída sem venda: registrar a venda (quem registra vendas).
    if (l.status === 'concluida' && !l.venda_id && !l.meta_p1_numero && pode('registrar_venda')) b.push(botao('vender', l.id, '🧾 Registrar venda', 'botao-primario'));
    if (!pode('gerenciar_lavagens')) return b.length ? `<div class="lavagem-acoes">${b.join('')}</div>` : '';
    if (l.status === 'fila') {
      b.push(botao('subir', l.id, '⬆️', 'botao', i === 0 ? ' disabled title="Já é a primeira"' : ' title="Subir na fila"'));
      b.push(botao('descer', l.id, '⬇️', 'botao', i === fila.length - 1 ? ' disabled title="Já é a última"' : ' title="Descer na fila"'));
      // Só dá para iniciar com máquina livre.
      const ocupada = maquinasLivres() < 1;
      b.push(botao('iniciar', l.id, '▶️ Iniciar lavagem', 'botao-primario',
        ocupada ? ' disabled title="Todas as máquinas estão ocupadas: conclua uma lavagem para iniciar a próxima"' : ''));
    }
    // "secando" é de lavagens antigas: tratada como em andamento.
    if (['lavando', 'secando'].includes(l.status)) {
      b.push(botao('concluir', l.id, '✅ Concluir lavagem', 'botao-primario'));
      b.push(botao('voltar', l.id, '↩️ Voltar para a fila'));
    }
    // Pagamento antecipado ao cliente (sai do caixa da organização; ao concluir, deposita-se org + cliente).
    if (l.status !== 'cancelada' && !l.venda_id && !l.meta_p1_numero) {
      b.push(l.pago_antecipado
        ? botao('despagar', l.id, '↩️ Desfazer pagamento', 'botao', ' title="Desmarcar o pagamento antecipado ao cliente"')
        : botao('pagar', l.id, '💵 Pagar antecipado', 'botao', ' title="O cliente recebe agora, com dinheiro da organização"'));
    }
    // Dinheiro de entrada de P1: corrige-se ou cancela-se pela entrada (Metas de P1).
    if (['fila', 'lavando', 'secando'].includes(l.status) && !l.meta_p1_numero) {
      b.push(botao('editar', l.id, '✏️ Editar'));
      b.push(botao('cancelar', l.id, '✖ Cancelar', 'botao-perigo'));
    }
    if (l.status === 'concluida') b.push(botao('voltar', l.id, '↩️ Desfazer conclusão'));
    if (l.status === 'cancelada' && !l.meta_p1_numero) b.push(botao('reabrir', l.id, '♻️ Reabrir (volta ao fim da fila)'));
    return `<div class="lavagem-acoes">${b.join('')}</div>`;
  }

  function cartao(l, i, lista, prev) {
    const [icone, etapa, cor] = ETAPAS[l.status] || ['', l.status, ''];
    const p = prev && prev.mapa[l.id];
    const min = minutosDe(l);
    const dur = p ? (p.fim - p.inicio) / 60000 : 0;
    // Lotes e máquinas (quando a lavagem passa do máximo de uma máquina ou ocupa mais de uma).
    const lotes = (p && p.lotes) || lotesDe(l);
    const maqTexto = p && (lotes > 1 || p.maquinas > 1) ? ` · ${lotes} lote${lotes > 1 ? 's' : ''} em ${p.maquinas} máquina${p.maquinas > 1 ? 's' : ''}` : '';
    let tempo = '';
    if (l.status === 'fila' && p) {
      tempo = min
        ? `⏱ ${BD.tempoTexto(dur)}${maqTexto} · começa ${p.inicio <= prev.agora + 30000 ? 'agora' : `em ~${BD.tempoTexto((p.inicio - prev.agora) / 60000)} (${hora(p.inicio)})`} · pronta ~${hora(p.fim)}`
        : '⏱ sem tempo no cadastro do serviço';
    } else if (emAndamento(l) && p) {
      const pct = min ? Math.min(100, Math.max(0, ((prev.agora - p.inicio) / (dur * 60000)) * 100)) : 100;
      const falta = (p.fim - prev.agora) / 60000;
      tempo = `<div class="lavagem-progresso" aria-hidden="true"><span style="width:${pct.toFixed(1)}%"></span></div>`
        + (min && falta > 0
          ? `⏱ faltam ~${BD.tempoTexto(falta)} (pronta ~${hora(p.fim)}) · começou ${hora(p.inicio)}${maqTexto}`
          : `✅ tempo estimado concluído${min ? ` às ${hora(p.fim)}` : ''}: conclua para liberar a próxima`);
    } else if (l.status === 'concluida') {
      tempo = `✅ concluída em ${BD.dataHoraBR(l.concluida_em)}`;
    } else if (l.status === 'cancelada') {
      tempo = `✖ cancelada em ${BD.dataHoraBR(l.cancelada_em)}${l.cancelada_motivo ? ': ' + esc(l.cancelada_motivo) : ''}`;
    }
    const deP1 = l.meta_p1_numero != null;
    const tipo = (deP1 ? `<span class="etiqueta parceria">🏎️ Entrada de P1 #${esc(l.meta_p1_numero)}</span>` : l.com_parceria
      ? `<span class="etiqueta parceria">🤝 Parceria${l.parceria_nome ? ' — ' + esc(l.parceria_nome) : ''}</span>`
      : l.membro ? '<span class="etiqueta parceria">🐉 Membro</span>' : '<span class="etiqueta sem-valor">🛣️ Pista</span>')
      + (l.pago_antecipado ? `<span class="etiqueta pago" title="Pago ao cliente${l.pago_por ? ' por ' + esc(l.pago_por) : ''}${l.pago_em ? ' em ' + esc(BD.dataHoraBR(l.pago_em)) : ''}">💵 PAGO</span>` : '');
    const pago = !!l.pago_antecipado;
    const deposito = Number(l.valor_organizacao) + (pago || deP1 ? Number(l.valor_cliente || 0) : 0); // P1: todo o dinheiro limpo é da organização
    const pct = (v) => String(Number(v || 0)).replace('.', ',') + '%';
    return `
      <article class="lavagem-item lavagem-${esc(l.status)}">
        <div class="lavagem-topo">
          ${l.status === 'fila' ? `<span class="lavagem-posicao">${i + 1}º</span>` : ''}
          <div class="lavagem-cliente">
            <strong>${esc(l.nome)}</strong> <span class="dica">#${l.numero}</span>
            <div class="lavagem-dados">${deP1 ? '💵 Dinheiro sujo de P1' : `🆔 ${copiavel(l.id_cliente, 'ID')}`}${l.contato ? ` · 📞 ${copiavel(l.contato, 'contato')}` : ''}</div>
          </div>
          <div class="lavagem-etiquetas"><span class="etiqueta ${cor}">${icone} ${etapa}</span>${tipo}</div>
        </div>
        <ul class="lavagem-valores">
          <li><span>Valor a lavar</span><strong>${formatarValor(l.valor)}</strong></li>
          ${(l.materiais || []).length
            ? `<li><span>🧰 Materiais</span><strong>${l.materiais.map((m) => `${Number(m.quantidade).toLocaleString('pt-BR')} ${esc(m.material)}`).join(' · ')}</strong></li>`
            : Number(l.alvejante) > 0 ? `<li><span>🧴 ${esc(l.alvejante_nome || 'Alvejante')}</span><strong>${Number(l.alvejante).toLocaleString('pt-BR')} und.</strong></li>` : ''}
          <li><span>💸 Custo</span><span>− ${formatarValor(Number(l.valor_lavagem) + Number(l.valor_secagem || 0))}</span></li>
          ${deposito > 0 ? `<li class="lavagem-painel"><span>🏦 Depositar no painel (${deP1 ? (Number(l.valor_organizacao) > 0 ? `${formatarValor(l.valor_cliente)} da entrada + ${formatarValor(l.valor_organizacao)} da taxa de lavagem` : 'todo o dinheiro limpo') : pago ? 'organização + cliente, de uma vez' : 'organização'})</span><strong>${formatarValor(deposito)}</strong>
            <button type="button" class="botao botao-pequeno" data-copiar="${esc(Math.round(deposito))}">📋</button></li>` : '<li class="lavagem-painel"><span>🏦 Painel</span><span>nada a depositar (membro)</span></li>'}
          ${deP1 ? '' : `<li class="lavagem-devolver"><span>💵 ${pago ? 'Cliente (taxa ' + pct(l.taxa_cliente) + ')' : `Devolver ao cliente (taxa ${pct(l.taxa_cliente)})`}</span>
            <strong>${pago ? `✅ PAGO · ${formatarValor(l.valor_cliente)}` : formatarValor(l.valor_cliente)}</strong>
            ${pago ? '' : `<button type="button" class="botao botao-pequeno" data-copiar="${esc(Math.round(Number(l.valor_cliente)))}">📋</button>`}</li>`}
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
    // Na aba Histórico: quantas concluídas ainda estão sem a venda registrada.
    const semVenda = historico.filter((l) => l.status === 'concluida' && !l.venda_id && !l.meta_p1_numero).length;
    $('aba-historico-pendentes').hidden = !semVenda;
    $('aba-historico-pendentes').textContent = semVenda ? `${semVenda} sem venda` : '';

    const soma = (lista, campo) => lista.reduce((s, l) => s + Number(l[campo] || 0), 0);
    $('kpi-fila').textContent = fila.length;
    $('kpi-fila-valor').textContent = fila.length ? formatarValor(soma(fila, 'valor')) : '';
    $('kpi-andamento').textContent = andamento.length;
    const total = BD.configLavagemAtual().maquinas;
    const livres = Math.max(0, maquinasLivres());
    $('kpi-andamento-detalhe').textContent = total
      ? `${livres} de ${total} máquina${total > 1 ? 's' : ''} livre${livres === 1 ? '' : 's'}`
      : 'nenhuma máquina cadastrada (Gestão)';
    const livreEm = (prev.vazia - prev.agora) / 60000;
    $('kpi-tempo').textContent = livreEm > 0.01 ? BD.tempoTexto(livreEm) : 'agora';
    $('kpi-tempo-hora').textContent = livreEm > 0.01 ? `~${hora(prev.vazia)}` : '';
    const inicioHoje = new Date(); inicioHoje.setHours(0, 0, 0, 0);
    const hoje = historico.filter((l) => l.status === 'concluida' && new Date(l.concluida_em) >= inicioHoje);
    $('kpi-hoje').textContent = hoje.length;
    $('kpi-hoje-valor').textContent = hoje.length ? `${formatarValor(soma(hoje, 'valor'))} lavados · painel ${formatarValor(soma(hoje, 'valor_organizacao') + soma(hoje.filter((l) => l.meta_p1_numero), 'valor_cliente'))}` : '';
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
      db.from('produtos').select('id, nome, icone, ativo, servico, permite_parceria, preco_sem_parceria, preco_com_parceria, taxa_maquina, taxa_secagem, taxa_pista, taxa_parceria, taxa_membro, minutos_por_10mil, craft')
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
      return BD.formLavagem({ servicos, parcerias, lavagem: l, aoSalvar: carregar });
    }
    if (b.dataset.acao === 'cancelar') {
      lavagemCancelando = l;
      $('cancelar-lavagem-info').textContent = `#${l.numero} — ${l.nome} · ${formatarValor(l.valor)}`;
      $('cancelar-lavagem-motivo').value = '';
      $('cancelar-lavagem-erro').hidden = true;
      return BD.abrirModal($('modal-cancelar-lavagem'), $('cancelar-lavagem-motivo'));
    }
    if (b.dataset.acao === 'vender') return abrirVenda(l);
    if (b.dataset.acao === 'pagar' && !confirm(`Pagar agora ${formatarValor(l.valor_cliente)} a ${l.nome} (ID ${l.id_cliente}) com dinheiro da organização?\n\nAo concluir, deposite no painel a parte da organização + a do cliente, de uma vez.`)) return;
    const ok = await executar(b.dataset.acao, l.id);
    if (ok && b.dataset.acao === 'pagar') BD.toast(`💵 Lavagem #${l.numero}: cliente marcado como PAGO.`, 'ok');
    if (ok && b.dataset.acao === 'concluir') {
      // Concluiu: oferece registrar a venda, como na calculadora (se ainda não tem venda).
      const atual = todas().find((x) => x.id === l.id) || l;
      if (atual.meta_p1_numero) BD.toast(`✅ Lavagem #${l.numero} concluída (entrada de P1 #${atual.meta_p1_numero}): deposite ${formatarValor(Number(atual.valor_organizacao) + Number(atual.valor_cliente))} no painel.`, 'ok');
      else if (!atual.venda_id && pode('registrar_venda')) abrirVenda(atual);
      else BD.toast(l.pago_antecipado
        ? `✅ Lavagem #${l.numero} concluída: cliente já pago; deposite ${formatarValor(Number(l.valor_organizacao) + Number(l.valor_cliente))} no painel.`
        : `✅ Lavagem #${l.numero} concluída: devolver ${formatarValor(l.valor_cliente)} a ${l.nome}.`, 'ok');
    }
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
  document.querySelectorAll('input[name="historico"]').forEach((r) => r.addEventListener('change', carregar));

  // Abas: a fila (em andamento e na fila) e o histórico.
  function mostrarAba(nome) {
    document.querySelectorAll('[data-aba-lavagens]').forEach((b) => b.setAttribute('aria-selected', String(b.dataset.abaLavagens === nome)));
    $('aba-lavagens-fila').hidden = nome !== 'fila';
    $('aba-lavagens-historico').hidden = nome !== 'historico';
  }
  document.querySelectorAll('[data-aba-lavagens]').forEach((b) => b.addEventListener('click', () => mostrarAba(b.dataset.abaLavagens)));

  // Recalcula os tempos a cada 15 s e busca a fila de novo a cada 30 s (com a aba visível).
  setInterval(() => { if (!document.hidden && ativas.length && !ocupado) renderizar(); }, 15000);
  setInterval(() => {
    if (!document.hidden && !ocupado && document.querySelector('.modal-fundo:not([hidden])') === null) carregar();
  }, 30000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden && perfil) carregar(); });

  // ---------------------------------------------------------------- venda da lavagem concluída
  // Mesma confirmação da calculadora: o serviço com a quantidade (valor ÷ preço bruto), o valor total (bruto − custos),
  // o que depositar no painel e o que devolver ao cliente, com copiar, e o print opcional. O banco refaz a conta.

  let printsAtivo = false;
  let vendaLavagem = null; // lavagem da venda aberta no modal
  let vendaPrint = null; // print colado ou escolhido (já reduzido)
  const vendaValores = { organizacao: 0, cliente: 0 };
  const modalVenda = $('modal-venda-lavagem');

  function definirVendaPrint(arquivo) {
    vendaPrint = arquivo;
    const img = $('venda-print-img');
    if (img.src) URL.revokeObjectURL(img.src);
    img.removeAttribute('src');
    if (arquivo) img.src = URL.createObjectURL(arquivo);
    $('venda-print-previa').hidden = !arquivo;
    $('venda-print-colar').hidden = !!arquivo;
  }

  async function receberVendaPrint(arquivo) {
    try {
      definirVendaPrint(await BD.prepararPrint(arquivo));
      $('venda-print-status').hidden = true;
    } catch (erro) {
      $('venda-print-status').textContent = '⚠️ ' + BD.mensagemErro(erro);
      $('venda-print-status').hidden = false;
    }
  }

  // Pago antecipado: o cliente já recebeu (com dinheiro da organização); deposita-se no painel org + cliente, de uma vez.
  function mostrarVendaValores(organizacao, cliente) {
    const pago = !!(vendaLavagem && vendaLavagem.pago_antecipado);
    vendaValores.cliente = Math.round(Number(cliente || 0)); // sem centavos: não dá para depositar centavos
    vendaValores.organizacao = Math.round(Number(organizacao || 0)) + (pago ? vendaValores.cliente : 0);
    $('venda-lavagem-org').textContent = formatarValor(vendaValores.organizacao);
    $('venda-lavagem-org-rotulo').innerHTML = pago
      ? '🏦 Depositar no painel <small class="dica">(organização + cliente pago antecipado, de uma vez)</small>'
      : '🏦 Depositar no painel <small class="dica">(organização; a comissão é paga no fechamento da semana)</small>';
    $('venda-lavagem-devolver-rotulo').textContent = pago ? '💵 Cliente (pago antecipado)' : '💵 Devolver ao cliente';
    $('venda-lavagem-devolver').textContent = pago ? `✅ PAGO · ${formatarValor(vendaValores.cliente)}` : formatarValor(vendaValores.cliente);
    $('venda-lavagem-devolver-copiar').hidden = pago;
    // Membro sem pagamento antecipado: nada a depositar no painel.
    $('venda-lavagem-org').closest('.resumo-copiar').hidden = vendaValores.organizacao <= 0;
    modalVenda.querySelectorAll('[data-copiar-venda]').forEach((b) => { b.textContent = '📋 Copiar'; });
  }

  function modoVendaRegistrada(registrada) {
    modalVenda.classList.toggle('registrada', registrada);
    $('venda-lavagem-icone').hidden = !registrada;
    $('venda-lavagem-botoes').hidden = registrada;
    $('venda-lavagem-sucesso').hidden = !registrada;
    $('venda-print-area').hidden = registrada || !printsAtivo;
  }

  function abrirVenda(l) {
    vendaLavagem = l;
    const servico = servicos.find((s) => s.id === l.produto_id);
    const preco = servico ? Number(l.com_parceria && servico.permite_parceria !== false ? servico.preco_com_parceria : servico.preco_sem_parceria) : 0;
    const qtd = preco > 0 ? Math.round(Number(l.valor) / preco) : 0;
    const limpo = Number(l.valor) - Number(l.valor_lavagem || 0) - Number(l.valor_secagem || 0);
    const precisaParceria = l.com_parceria && !l.parceria_id;
    $('venda-lavagem-titulo').textContent = `Registrar venda — lavagem #${l.numero}`;
    $('venda-lavagem-texto').textContent = 'Lavagem concluída. Confira os dados e registre a venda.';
    $('venda-lavagem-tipo').textContent = l.com_parceria ? '🤝 Parceria' : l.membro ? '🐉 Membro (sem comissão)' : '🛣️ Pista';
    $('venda-lavagem-cliente').textContent = l.com_parceria ? (l.parceria_nome || '— (escolha abaixo)') : `${l.nome} · ID ${l.id_cliente}`;
    $('venda-lavagem-parceria-bloco').hidden = !precisaParceria;
    $('venda-lavagem-parceria').innerHTML = '<option value="">Selecione o parceiro…</option>'
      + parcerias.map((p) => `<option value="${esc(p.id)}">${esc(p.nome)}</option>`).join('');
    $('venda-lavagem-parceria').classList.remove('invalido');
    $('venda-lavagem-itens').innerHTML = `<li class="resumo-servico"><span>${servico ? BD.iconeProduto(servico, 'chip-img') : '🫧'} ${esc(l.produto_nome)}${qtd ? ` x${qtd.toLocaleString('pt-BR')}` : ''}</span><span>${formatarValor(limpo)}</span>
      <small>🫧 Valor lavado ${formatarValor(l.valor)} · 💸 custo ${formatarValor(Number(l.valor_lavagem || 0) + Number(l.valor_secagem || 0))}</small></li>`;
    $('venda-lavagem-total').textContent = formatarValor(limpo);
    mostrarVendaValores(l.valor_organizacao, l.valor_cliente);
    definirVendaPrint(null);
    $('venda-print-status').hidden = true;
    $('venda-lavagem-erro').hidden = true;
    $('venda-lavagem-ok').disabled = false;
    $('venda-lavagem-ok').textContent = '✅ Registrar venda';
    modoVendaRegistrada(false);
    BD.abrirModal(modalVenda, precisaParceria ? $('venda-lavagem-parceria') : $('venda-lavagem-ok'));
  }

  $('venda-lavagem-ok').addEventListener('click', async () => {
    const botao = $('venda-lavagem-ok');
    const l = vendaLavagem;
    if (botao.disabled || !l) return;
    const parceria = $('venda-lavagem-parceria').value || null;
    if (l.com_parceria && !l.parceria_id && !parceria) {
      $('venda-lavagem-parceria').classList.add('invalido');
      $('venda-lavagem-parceria').focus();
      $('venda-lavagem-erro').textContent = 'Selecione o parceiro (cliente da venda).';
      $('venda-lavagem-erro').hidden = false;
      return;
    }
    botao.disabled = true;
    botao.textContent = '⏳ Registrando…';
    const { data, error } = await db.rpc('registrar_venda_lavagem', { p_lavagem_id: l.id, p_parceria_id: parceria });
    botao.disabled = false;
    botao.textContent = '✅ Registrar venda';
    if (error) {
      $('venda-lavagem-erro').textContent = `Não foi possível registrar a venda: ${BD.mensagemErro(error)}`;
      $('venda-lavagem-erro').hidden = false;
      return;
    }
    // O banco refaz a conta com o cadastro atual: mostra os valores que ficaram na venda.
    mostrarVendaValores(data.total, data.pago_cliente != null ? data.pago_cliente : vendaValores.cliente);
    $('venda-lavagem-titulo').textContent = 'Venda registrada!';
    $('venda-lavagem-texto').textContent = 'Venda salva e enviada para o Discord.';
    $('venda-lavagem-detalhe').textContent = `Venda #${data.numero} · lavagem #${l.numero} · sua comissão ${formatarValor(data.comissao)}`
      + (data.pago_cliente != null ? (l.pago_antecipado ? ` · cliente já pago (${formatarValor(data.pago_cliente)})` : ` · devolver ao cliente ${formatarValor(data.pago_cliente)}`) : '');
    const print = vendaPrint;
    modoVendaRegistrada(true);
    $('venda-lavagem-fechar').focus();
    if (print) BD.enviarPrint(data.id, print, $('venda-print-status'));
    carregar();
  });

  modalVenda.querySelectorAll('[data-copiar-venda]').forEach((b) => b.addEventListener('click', () => {
    const v = Math.round(vendaValores[b.dataset.copiarVenda] * 100) / 100;
    BD.copiar(String(v)).then(() => { b.textContent = '✅ Copiado!'; });
  }));
  const fecharVenda = () => {
    BD.fecharModal(modalVenda);
    vendaLavagem = null;
    definirVendaPrint(null);
  };
  $('venda-lavagem-depois').addEventListener('click', () => {
    const l = vendaLavagem;
    fecharVenda();
    if (l) BD.toast(`Lavagem #${l.numero} concluída sem venda. Registre depois pelo histórico (🧾 Registrar venda).`, 'ok');
  });
  $('venda-lavagem-fechar').addEventListener('click', fecharVenda);
  modalVenda.addEventListener('click', (e) => { if (e.target === modalVenda && modalVenda.classList.contains('registrada')) fecharVenda(); });
  $('venda-lavagem-parceria').addEventListener('change', (e) => {
    e.target.classList.remove('invalido');
    $('venda-lavagem-erro').hidden = true;
    $('venda-lavagem-cliente').textContent = e.target.value ? e.target.selectedOptions[0].textContent : '— (escolha abaixo)';
  });
  document.addEventListener('paste', (e) => {
    if (modalVenda.hidden || $('venda-print-area').hidden) return;
    const item = [...(e.clipboardData?.items || [])].find((i) => i.type.startsWith('image/'));
    if (!item) return;
    e.preventDefault();
    receberVendaPrint(item.getAsFile());
  });
  $('venda-print-colar').addEventListener('click', () => $('venda-print-arquivo').click());
  $('venda-print-colar').addEventListener('keydown', (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); $('venda-print-arquivo').click(); } });
  $('venda-print-arquivo').addEventListener('change', (e) => { if (e.target.files[0]) receberVendaPrint(e.target.files[0]); e.target.value = ''; });
  $('venda-print-remover').addEventListener('click', () => definirVendaPrint(null));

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
      mostrarLogin('Entre com a sua conta do Discord para ver as filas de fabricação.', BD.mensagemErro(erro));
    }
  });

  async function iniciar() {
    const erroLogin = BD.erroDoLogin();
    let p;
    try {
      p = await BD.perfil();
    } catch (erro) {
      return mostrarLogin('Entre com a sua conta do Discord para ver as filas de fabricação.', BD.mensagemErro(erro));
    }
    if (!p) return mostrarLogin('Entre com a sua conta do Discord para ver as filas de fabricação.', erroLogin && 'O Discord não completou o login: ' + erroLogin);
    if (!p.cadastrado && !p.admin) {
      $('lavagens-entrar').textContent = 'Entrar com outra conta';
      return mostrarLogin(p.solicitacao && p.solicitacao.status === 'pendente' ? 'Seu pedido de cadastro está aguardando a aprovação da liderança.' : 'Sua conta do Discord ainda não tem cadastro. Peça o acesso na calculadora (página inicial).');
    }
    BD.ajustarLinksTopo(p);
    if (!BD.pode(p, 'ver_lavagens')) {
      $('lavagens-entrar').textContent = 'Entrar com outra conta';
      return mostrarLogin('O seu perfil não tem acesso à página Fabricação. Peça à liderança para ajustar o seu perfil.');
    }
    perfil = p;
    $('lavagens-login').hidden = true;
    $('lavagens-app').hidden = false;
    $('lavagens-agendar').hidden = !pode('agendar_lavagem') || !pode('ver_calculadora');
    db.rpc('prints_ativo').then(({ data }) => { printsAtivo = !!data; });
    BD.iniciarMochilas(p);
    await Promise.all([carregarCatalogo(), BD.configLavagem()]);
    carregar();
    BD.novidades(p);
  }

  iniciar();
})();
