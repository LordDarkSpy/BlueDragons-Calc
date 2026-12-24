// Página ⚔️ Ações e P1: registro das ações dos Elites (nome, vitória, empate ou derrota, dinheiro ganho) e das entradas da meta
// de P1 (itens pegos, itens perdidos, dinheiro sujo). Cada aba só aparece para quem tem a permissão dela
// (registrar_acao / registrar_p1, ex.: perfil ligado ao cargo do Discord); cancelar exige também gerenciar_registros.
// O bônus (percentual da Gestão) vai para quem registrou, no pagamento semanal. O banco confere tudo.
(function () {
  const { db, esc, formatarValor } = BD;
  const $ = (id) => document.getElementById(id);

  if (!db) {
    BD.mostrarErroConfig($('principal'));
    return;
  }

  let perfil = null;
  let cfg = { percentual_acao: 0, percentual_p1: 0 };
  let aba = null;
  const registros = { acao: [], p1: [] };
  let cancelando = null;
  let membros = [];        // opções: [{ id, nome, usuario, cadastrado }]

  const pode = (p) => BD.pode(perfil, p);
  const permissaoDe = { acao: 'registrar_acao', p1: 'registrar_p1' };
  const tabelaDe = { acao: 'acoes', p1: 'metas_p1' };
  const pctTexto = (x) => `${(Math.round(Number(x || 0) * 1000) / 10).toLocaleString('pt-BR')}%`;

  // Valor digitado (aceita 1.000.000 ou 1000000,50).
  function lerValor(texto) {
    const t = String(texto || '').trim().replace(/\s|R\$|\$/g, '');
    if (!t) return 0;
    const n = Number(t.includes(',') ? t.replace(/\./g, '').replace(',', '.') : t.replace(/\./g, ''));
    return Number.isFinite(n) ? n : NaN;
  }
  $('acao-valor').addEventListener('input', () => desenharParticipantes());
  $('p1-valor').addEventListener('input', () => seletorP1.desenhar());
  ['acao-valor', 'p1-valor'].forEach((id) => $(id).addEventListener('blur', (e) => {
    const n = lerValor(e.target.value);
    if (n > 0) e.target.value = n.toLocaleString('pt-BR', { maximumFractionDigits: 2 });
  }));

  // ---------------------------------------------------------------- login

  function mostrarLogin(texto, erro) {
    $('registros-app').hidden = true;
    $('registros-login').hidden = false;
    $('registros-login-texto').textContent = texto;
    $('registros-login-erro').hidden = !erro;
    $('registros-login-erro').textContent = erro || '';
  }

  $('registros-entrar').addEventListener('click', async (e) => {
    const botao = e.currentTarget;
    const { data: { session } } = await db.auth.getSession();
    if (session) await BD.sair();
    botao.disabled = true;
    botao.textContent = '⏳ Abrindo o Discord…';
    try {
      await BD.entrarComDiscord();
    } catch (erro) {
      botao.disabled = false;
      botao.textContent = 'Entrar com Discord';
      mostrarLogin('Entre com a sua conta do Discord.', BD.mensagemErro(erro));
    }
  });

  async function iniciar() {
    const erroLogin = BD.erroDoLogin();
    try {
      perfil = await BD.perfil();
    } catch (erro) {
      return mostrarLogin('Entre com a sua conta do Discord.', BD.mensagemErro(erro));
    }
    if (!perfil) return mostrarLogin('Entre com a sua conta do Discord.', erroLogin && 'O Discord não completou o login: ' + erroLogin);
    BD.ajustarLinksTopo(perfil);
    $('registros-entrar').textContent = 'Entrar com outra conta';
    if (!perfil.cadastrado && !perfil.lider) {
      return mostrarLogin(perfil.solicitacao && perfil.solicitacao.status === 'pendente'
        ? 'Seu pedido de cadastro está aguardando a aprovação da liderança.'
        : 'Sua conta do Discord ainda não tem cadastro. Peça o acesso na calculadora (página inicial).');
    }
    const abas = ['acao', 'p1'].filter((t) => pode(permissaoDe[t]));
    if (!abas.length) return mostrarLogin('O seu perfil não tem acesso às ações nem às metas de P1. Peça à liderança para ajustar o seu perfil.');
    document.querySelectorAll('[data-registro]').forEach((b) => { b.hidden = !abas.includes(b.dataset.registro); });
    $('usuario-registros').textContent = perfil.nome || perfil.apelido || '';
    $('usuario-registros').hidden = false;
    $('registros-login').hidden = true;
    $('registros-app').hidden = false;
    seletores.forEach((x) => x.desenhar()); // o seu nome nos chips padrão (responsável e P1)
    const { data } = await db.rpc('registros_config');
    if (data) cfg = data;
    $('acao-regra').textContent = `Registre cada ação feita. O responsável é quem registra, a não ser que você indique outro. Bônus de ${pctTexto(cfg.percentual_acao)} sobre o dinheiro ganho, dividido igualmente entre o responsável e os participantes, no pagamento da semana.`
      + (Number(cfg.meta_acao) > 0 ? ` Meta semanal de ${formatarValor(cfg.meta_acao)} por pessoa: cada um só recebe a sua parte se a soma das ações de que participou na semana atingir a meta.` : '');
    $('p1-regra').textContent = `Registre cada entrada da meta de P1. O P1 é você, a não ser que indique outro. Bônus de ${pctTexto(cfg.percentual_p1)} sobre o dinheiro sujo, para o P1 informado, no pagamento da semana.`
      + (Number(cfg.meta_p1) > 0 ? ` Meta semanal de ${formatarValor(cfg.meta_p1)}: o P1 só recebe se a soma das entradas dele na semana atingir a meta.` : '');
    carregarMembros();
    desenharParticipantes();
    const pedida = location.hash.replace('#', '');
    mostrarAba(abas.includes(pedida) ? pedida : abas[0]);
    BD.novidades(perfil);
  }

  function mostrarAba(tipo) {
    aba = tipo;
    document.querySelectorAll('[data-registro]').forEach((b) => b.setAttribute('aria-selected', String(b.dataset.registro === tipo)));
    $('registro-acao').hidden = tipo !== 'acao';
    $('registro-p1').hidden = tipo !== 'p1';
    history.replaceState(null, '', '#' + tipo);
    carregar();
  }
  document.querySelectorAll('[data-registro]').forEach((b) => b.addEventListener('click', () => mostrarAba(b.dataset.registro)));

  // ---------------------------------------------------------------- lista

  function desde() {
    const p = document.querySelector('input[name="registros-periodo"]:checked').value;
    if (p === 'semana') { const d = BD.inicioSemana(new Date()); d.setHours(0, 0, 0, 0); return d; }
    const d = new Date(); d.setHours(0, 0, 0, 0); d.setDate(d.getDate() - Number(p)); return d;
  }

  async function carregar() {
    const tipo = aba;
    if (!tipo) return;
    const lista = $(`${tipo}-lista`);
    lista.innerHTML = '<p class="carregando">Carregando…</p>';
    let q = db.from(tabelaDe[tipo]).select('*').gte('criado_em', desde().toISOString()).order('criado_em', { ascending: false }).limit(500);
    if (!$('registros-canceladas').checked) q = q.eq('cancelada', false);
    const { data, error } = await q;
    if (tipo !== aba) return;
    if (error) { lista.innerHTML = `<p class="status erro">${esc(BD.mensagemErro(error))}</p>`; return; }
    registros[tipo] = data || [];
    desenhar(tipo);
  }

  function cartao(tipo, r) {
    const cancelar = !r.cancelada && pode('gerenciar_registros')
      ? `<button type="button" class="botao-perigo botao-pequeno" data-cancelar="${esc(r.id)}">✖ Cancelar</button>` : '';
    const linhas = tipo === 'acao'
      ? `<strong>${esc(r.nome)}</strong> ${r.vitoria ? '<span class="etiqueta ativo">🏆 Vitória</span>' : r.empate ? '<span class="etiqueta pendente">🤝 Empate</span>' : '<span class="etiqueta inativo">💀 Derrota</span>'}`
      : `<strong>Entrada de P1</strong>${r.p1_nome ? ` — 🎯 ${esc(r.p1_nome)}` : ''}`;
    // O responsável (o indicado, ou quem registrou) entra na divisão; nos registros novos ele já é o primeiro da lista.
    const resp = r.responsavel_nome || r.vendedor_nome;
    const part = (r.participantes || []).slice();
    if (tipo === 'acao' && !part.some((x) => semAcento(x.nome) === semAcento(resp))) part.unshift({ nome: resp });
    const parte = part.length ? Math.round(Number(r.bonus) / part.length) : Number(r.bonus);
    const corpo = tipo === 'p1'
      ? `${r.itens_pegos ? `<p>📥 <strong>Pegos:</strong> ${esc(r.itens_pegos)}</p>` : ''}${r.itens_perdidos ? `<p>📤 <strong>Perdidos:</strong> ${esc(r.itens_perdidos)}</p>` : ''}`
      : `<p>👥 <strong>Participantes (${part.length}):</strong> ${part.map((x, i) => esc(x.nome) + (i === 0 ? ' 👑' : '')).join(', ')}</p>`;
    return `<article class="registro-cartao${r.cancelada ? ' cancelado' : ''}">
      <header>
        <span>#${esc(r.numero)} · ${linhas}</span>
        <span>${cancelar}</span>
      </header>
      ${corpo}
      <p>💰 ${tipo === 'acao' ? 'Ganho' : 'Dinheiro sujo'}: <strong>${formatarValor(r.valor)}</strong> · 🎁 bônus ${formatarValor(r.bonus)} (${pctTexto(r.percentual)})${tipo === 'acao' && part.length > 1 ? ` ÷ ${part.length} = <strong>${formatarValor(parte)}</strong> cada` : ''}</p>
      ${r.observacao ? `<p class="dica">📝 ${esc(r.observacao)}</p>` : ''}
      ${tipo === 'p1' ? `<p class="dica">🎁 Bônus para ${esc(r.p1_nome || r.vendedor_nome)}</p>` : ''}
      <p class="dica">${tipo === 'acao' ? `👑 Responsável ${esc(resp)}${r.responsavel_nome ? ` · 👤 registrado por ${esc(r.vendedor_nome)}` : ''}` : `👤 Registrado por ${esc(r.vendedor_nome)}`} · ${esc(BD.dataHoraBR(r.criado_em))}${r.cancelada ? ` · ✖ cancelado${r.cancelada_por ? ' por ' + esc(r.cancelada_por) : ''}${r.cancelada_motivo ? ': ' + esc(r.cancelada_motivo) : ''}` : ''}</p>
    </article>`;
  }

  function desenhar(tipo) {
    const lista = registros[tipo];
    $(`${tipo}-lista`).innerHTML = lista.length ? lista.map((r) => cartao(tipo, r)).join('') : '<p class="vazio">Nenhum registro no período.</p>';
    const validos = lista.filter((r) => !r.cancelada);
    const soma = (k) => validos.reduce((s, r) => s + Number(r[k] || 0), 0);
    $(`${tipo}-resumo`).textContent = validos.length
      ? `· ${validos.length} registro(s)${tipo === 'acao' ? ` · ${validos.filter((r) => r.vitoria).length} vitória(s) · ${validos.filter((r) => r.empate).length} empate(s)` : ''} · ${formatarValor(soma('valor'))} · bônus ${formatarValor(soma('bonus'))}`
      : '';
  }

  document.querySelectorAll('input[name="registros-periodo"]').forEach((r) => r.addEventListener('change', carregar));
  $('registros-canceladas').addEventListener('change', carregar);

  // ---------------------------------------------------------------- registrar

  function erro(id, texto) {
    $(id).hidden = !texto;
    $(id).textContent = texto || '';
  }

  $('form-acao').addEventListener('submit', async (e) => {
    e.preventDefault();
    const nome = $('acao-nome').value.trim();
    const resultado = document.querySelector('input[name="acao-resultado"]:checked');
    const valor = lerValor($('acao-valor').value);
    if (nome.length < 2) return erro('acao-erro', 'Informe o nome da ação.');
    if (!resultado) return erro('acao-erro', 'Informe se foi vitória, empate ou derrota.');
    if (!(valor >= 0)) return erro('acao-erro', 'Dinheiro ganho inválido.');
    erro('acao-erro', '');
    $('acao-salvar').disabled = true;
    const { data, error } = await db.rpc('registrar_acao', {
      p_nome: nome, p_vitoria: resultado.value === 'vitoria', p_empate: resultado.value === 'empate', p_valor: valor, p_observacao: $('acao-observacao').value.trim() || null,
      p_participantes: seletorParticipantes.lista,
      p_responsavel: responsavel(),
    });
    $('acao-salvar').disabled = false;
    if (error) return erro('acao-erro', BD.mensagemErro(error));
    $('form-acao').reset();
    seletorResponsavel.limpar();
    seletorParticipantes.limpar();
    BD.toast(`⚔️ Ação #${data.numero} registrada · 👑 ${data.responsavel}${Number(data.bonus) > 0 ? ` · bônus ${formatarValor(data.bonus)}${Number(data.participantes) > 1 ? ` ÷ ${data.participantes} = ${formatarValor(data.parte)} cada` : ''}` : ''}.`, 'ok');
    carregar();
  });

  $('form-p1').addEventListener('submit', async (e) => {
    e.preventDefault();
    const pegos = $('p1-pegos').value.trim();
    const perdidos = $('p1-perdidos').value.trim();
    const valor = lerValor($('p1-valor').value);
    const p1 = p1Escolhido();
    if (!p1) return erro('p1-erro', 'Informe o P1 (o membro que fez a entrada).');
    if (!(valor > 0)) return erro('p1-erro', 'Informe o dinheiro sujo ganho.');
    erro('p1-erro', '');
    $('p1-salvar').disabled = true;
    const { data, error } = await db.rpc('registrar_meta_p1', {
      p_itens_pegos: pegos || null, p_itens_perdidos: perdidos || null, p_valor: valor, p_observacao: $('p1-observacao').value.trim() || null,
      p_p1: p1,
    });
    $('p1-salvar').disabled = false;
    if (error) return erro('p1-erro', BD.mensagemErro(error));
    $('form-p1').reset();
    seletorP1.limpar();
    BD.toast(`🎯 Entrada de P1 #${data.numero} registrada${Number(data.bonus) > 0 ? ` · bônus ${formatarValor(data.bonus)} para ${data.p1}` : ''}.`, 'ok');
    carregar();
  });

  // ---------------------------------------------------------------- membros do Discord
  // Lista: membros do servidor do Discord (pelo apelido no servidor, lidos pelo bot) + cadastrados no site; ao digitar,
  // busca também direto no Discord. Dá para digitar um nome fora da lista. Um seletor por campo: os participantes da
  // ação (vários) e o P1 da meta (um só).

  const semAcento = (t) => String(t || '').normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase();
  const meuId = () => (perfil && perfil.discord_id) || null;
  const seletores = [];
  let membrosInfo = '';

  async function carregarMembros() {
    const { data, error } = await db.rpc('participantes_opcoes', { p_atualizar: false });
    membrosInfo = error ? BD.mensagemErro(error)
      : data.discord
        ? `${(data.membros || []).length} membros do Discord, pelo apelido no servidor${data.atualizado_em ? ` (lista de ${BD.dataHoraBR(data.atualizado_em)})` : ''}. Não achou? Digite o nome e tecle Enter.`
        : `Lista do Discord indisponível${data.erro ? ': ' + data.erro : ''}. Digite para buscar no Discord, ou o nome e tecle Enter.`;
    if (!error) membros = data.membros || [];
    seletores.forEach((x) => x.atualizar());
  }

  function juntarMembros(lista) {
    const porId = new Map(membros.map((m) => [m.id, m]));
    lista.forEach((m) => porId.set(m.id, { ...porId.get(m.id), ...m }));
    membros = [...porId.values()].sort((a, b) => semAcento(a.nome).localeCompare(semAcento(b.nome)));
  }

  // o: { prefixo (ids: <prefixo>s, <prefixo>-busca, <prefixo>-opcoes, <prefixo>s-fonte, <prefixo>s-atualizar),
  //      unico (um só), fixo (html do chip fixo, ex.: o responsável), excluir (ids que não aparecem), aoMudar }
  function criarSeletor(o) {
    const busca = $(`${o.prefixo}-busca`);
    const ul = $(`${o.prefixo}-opcoes`);
    const caixa = $(`${o.prefixo}s`);
    const fonte = $(`${o.prefixo}s-fonte`); // opcional
    const sel = { lista: [] };
    let visiveis = [];
    let editando = false; // com "padrao": a busca só aparece depois de clicar no chip padrão

    function desenhar() {
      const padrao = o.padrao && !sel.lista.length && !editando ? o.padrao() : '';
      caixa.innerHTML = (o.fixo ? o.fixo() : '') + padrao + sel.lista.map((x, i) => `<span class="participante-chip" title="${esc(x.id ? 'Membro do Discord' : 'Nome digitado')}">
        ${x.id ? '' : '✍️ '}${esc(x.nome)}<button type="button" data-tirar="${i}" aria-label="Tirar ${esc(x.nome)}">✕</button></span>`).join('');
      // Um só (P1): escolhido, o campo de busca some até tirar.
      busca.closest('.participantes-busca').hidden = !!(o.unico && sel.lista.length) || !!padrao;
      if (o.aoMudar) o.aoMudar(sel);
    }
    function filtrar() {
      const q = semAcento(busca.value.trim());
      const ja = new Set(sel.lista.map((x) => x.id || semAcento(x.nome)));
      (o.excluir ? o.excluir() : []).forEach((id) => id && ja.add(id));
      const aberto = q && document.activeElement === busca;
      visiveis = aberto
        ? membros.filter((m) => !ja.has(m.id) && (semAcento(m.nome).includes(q) || semAcento(m.usuario).includes(q))).slice(0, 30)
        : [];
      ul.innerHTML = visiveis.map((m, i) => `<li role="option" data-opcao="${i}" aria-selected="${i === 0}">${esc(m.nome)}${m.usuario && semAcento(m.usuario) !== semAcento(m.nome) ? `<small>@${esc(m.usuario)}</small>` : ''}${m.cadastrado ? '<small>· cadastrado</small>' : ''}</li>`).join('')
        + (aberto ? `<li role="option" data-opcao="novo" aria-selected="${!visiveis.length}">✍️ Adicionar "${esc(busca.value.trim())}" (fora da lista)</li>` : '');
      ul.hidden = !ul.children.length;
      busca.setAttribute('aria-expanded', String(!ul.hidden));
    }
    function escolher(op) {
      if (!o.unico && sel.lista.length >= 100) return BD.toast('No máximo 100 participantes.', 'erro');
      let novo = null;
      if (op === 'novo') {
        const nome = busca.value.replace(/\s+/g, ' ').trim().slice(0, 60);
        if (nome && !sel.lista.some((x) => !x.id && semAcento(x.nome) === semAcento(nome))) novo = { id: null, nome };
      } else if (visiveis[op]) {
        novo = { id: visiveis[op].id, nome: visiveis[op].nome };
      }
      if (novo) sel.lista = o.unico ? [novo] : sel.lista.concat(novo);
      if (novo) editando = false;
      busca.value = '';
      desenhar();
      filtrar();
      if (!o.unico) busca.focus();
    }

    caixa.addEventListener('click', (e) => {
      if (e.target.closest('[data-editar]')) {
        editando = true;
        desenhar();
        busca.focus();
        return;
      }
      const b = e.target.closest('[data-tirar]');
      if (!b) return;
      sel.lista.splice(Number(b.dataset.tirar), 1);
      desenhar();
      filtrar();
      if (o.unico) busca.focus();
    });
    let timer = null;
    let seq = 0;
    busca.addEventListener('input', () => {
      filtrar();
      clearTimeout(timer);
      const q = busca.value.trim();
      if (q.length < 2) return;
      timer = setTimeout(async () => {
        const n = ++seq;
        const { data } = await db.rpc('buscar_membros_discord', { p_texto: q });
        if (n !== seq || !Array.isArray(data) || !data.length) return;
        juntarMembros(data);
        filtrar();
      }, 350);
    });
    busca.addEventListener('focus', filtrar);
    busca.addEventListener('blur', () => setTimeout(() => {
      // saiu sem escolher: volta ao chip padrão
      if (o.padrao && editando && !busca.value.trim() && document.activeElement !== busca) { editando = false; desenhar(); }
      filtrar();
    }, 150));
    busca.addEventListener('keydown', (e) => {
      const itens = ul.querySelectorAll('li');
      if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
        if (!itens.length) return;
        e.preventDefault();
        const atual = [...itens].findIndex((li) => li.getAttribute('aria-selected') === 'true');
        const prox = (atual + (e.key === 'ArrowDown' ? 1 : -1) + itens.length) % itens.length;
        itens.forEach((li, i) => li.setAttribute('aria-selected', String(i === prox)));
        itens[prox].scrollIntoView({ block: 'nearest' });
      } else if (e.key === 'Enter') {
        e.preventDefault(); // não envia o formulário
        const li = [...itens].find((x) => x.getAttribute('aria-selected') === 'true');
        if (li) escolher(li.dataset.opcao === 'novo' ? 'novo' : Number(li.dataset.opcao));
      } else if (e.key === 'Backspace' && !busca.value && sel.lista.length && !o.unico) {
        sel.lista.pop();
        desenhar();
      } else if (e.key === 'Escape') {
        busca.value = '';
        filtrar();
      }
    });
    ul.addEventListener('mousedown', (e) => {
      const li = e.target.closest('[data-opcao]');
      if (!li) return;
      e.preventDefault(); // mantém o foco no campo
      escolher(li.dataset.opcao === 'novo' ? 'novo' : Number(li.dataset.opcao));
    });
    if ($(`${o.prefixo}s-atualizar`)) $(`${o.prefixo}s-atualizar`).addEventListener('click', carregarMembros);

    sel.atualizar = () => { if (fonte) fonte.textContent = membrosInfo; filtrar(); };
    sel.limpar = () => { sel.lista = []; busca.value = ''; editando = false; desenhar(); };
    sel.desenhar = desenhar;
    seletores.push(sel);
    desenhar();
    return sel;
  }

  // Responsável da ação: vazio = quem registra. Ele fica fixo nos participantes e sempre entra na divisão do bônus.
  let seletorResponsavel = null;
  const responsavel = () => (seletorResponsavel && seletorResponsavel.lista[0]) || null;
  const metaTexto = (m) => (Number(m) > 0 ? ` (só recebe quem somar ${formatarValor(m)} na semana)` : '');
  const seletorParticipantes = criarSeletor({
    prefixo: 'acao-participante',
    fixo: () => `<span class="participante-chip participante-responsavel" title="O responsável sempre entra na divisão do bônus">👑 ${esc(responsavel() ? responsavel().nome : ((perfil && (perfil.nome || perfil.apelido)) || 'Você'))} (responsável)</span>`,
    excluir: () => [responsavel() ? responsavel().id : meuId()],
    aoMudar: (sel) => {
      const r = responsavel();
      const total = sel.lista.filter((x) => !r || (x.id ? x.id !== r.id : semAcento(x.nome) !== semAcento(r.nome))).length + 1;
      $('acao-participantes-qtd').hidden = false;
      $('acao-participantes-qtd').textContent = total;
      const valor = lerValor($('acao-valor').value);
      const bonus = Math.round(Math.round(valor > 0 ? valor : 0) * Number(cfg.percentual_acao || 0));
      $('acao-divisao').textContent = bonus > 0
        ? `🎁 Bônus ${formatarValor(bonus)} ÷ ${total} = ${formatarValor(Math.round(bonus / total))} para cada${metaTexto(cfg.meta_acao)}` : '';
    },
  });
  const desenharParticipantes = () => seletorParticipantes.desenhar();
  // Padrão: você. Clicando no seu nome aparece a busca para escolher outro responsável; ✕ volta para você.
  seletorResponsavel = criarSeletor({
    prefixo: 'acao-responsavel', unico: true, aoMudar: desenharParticipantes,
    padrao: () => `<button type="button" class="participante-chip participante-responsavel participante-trocar" data-editar title="Clique para escolher outro responsável">👑 ${esc((perfil && (perfil.nome || perfil.apelido)) || 'Você')} <small>✏️ trocar</small></button>`,
  });

  // P1 da meta: um só; o bônus da entrada vai para ele. Padrão: você. Clicando no seu nome aparece a busca para
  // escolher outro P1; ✕ volta para você.
  const eu = () => perfil ? { id: meuId(), nome: perfil.nome || perfil.apelido || 'Você' } : null;
  const p1Escolhido = () => seletorP1.lista[0] || eu();
  const seletorP1 = criarSeletor({
    prefixo: 'p1-membro',
    unico: true,
    padrao: () => `<button type="button" class="participante-chip participante-responsavel participante-trocar" data-editar title="Clique para escolher outro P1">🎯 ${esc((perfil && (perfil.nome || perfil.apelido)) || 'Você')} <small>✏️ trocar</small></button>`,
    aoMudar: (sel) => {
      const valor = lerValor($('p1-valor').value);
      const bonus = Math.round(Math.round(valor > 0 ? valor : 0) * Number(cfg.percentual_p1 || 0));
      const p1 = sel.lista[0] || eu();
      $('p1-divisao').textContent = bonus > 0 && p1 ? `🎁 Bônus ${formatarValor(bonus)} para ${p1.nome}${metaTexto(cfg.meta_p1)}` : '';
    },
  });

  // ---------------------------------------------------------------- cancelar

  const modalCancelar = $('modal-cancelar-registro');
  document.addEventListener('click', (e) => {
    const b = e.target.closest('[data-cancelar]');
    if (!b) return;
    const r = registros[aba].find((x) => x.id === b.dataset.cancelar);
    if (!r) return;
    cancelando = { tipo: aba, r };
    $('cancelar-registro-info').textContent = aba === 'acao'
      ? `Ação #${r.numero} — ${r.nome} (${formatarValor(r.valor)}), de ${r.vendedor_nome}`
      : `Entrada de P1 #${r.numero} (${formatarValor(r.valor)}), de ${r.vendedor_nome}`;
    $('cancelar-registro-motivo').value = '';
    erro('cancelar-registro-erro', '');
    BD.abrirModal(modalCancelar, $('cancelar-registro-motivo'));
  });
  $('cancelar-registro-voltar').addEventListener('click', () => BD.fecharModal(modalCancelar));
  $('form-cancelar-registro').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!cancelando) return;
    const motivo = $('cancelar-registro-motivo').value.trim();
    if (motivo.length < 3) return erro('cancelar-registro-erro', 'Informe o motivo do cancelamento.');
    $('cancelar-registro-confirmar').disabled = true;
    const { error } = await db.rpc('cancelar_registro', { p_tipo: cancelando.tipo, p_id: cancelando.r.id, p_motivo: motivo });
    $('cancelar-registro-confirmar').disabled = false;
    if (error) return erro('cancelar-registro-erro', BD.mensagemErro(error));
    BD.fecharModal(modalCancelar);
    BD.toast(`Registro #${cancelando.r.numero} cancelado.`, 'ok');
    cancelando = null;
    carregar();
  });

  iniciar();
})();
