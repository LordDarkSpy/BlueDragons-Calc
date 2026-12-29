// Página ⚔️ Ações e P1: agendamento das ações dos Elites (a escalação sai no Discord, com botões para participar; ao fechar,
// informa-se vitória, empate ou derrota, o dinheiro ganho e o que foi usado) e registro das entradas da meta de P1 (itens pegos, itens perdidos, dinheiro sujo). Cada área tem o seu botão no menu (#acao / #p1) e só aparece para quem tem a permissão dela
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
  const registros = { acao: [], p1: [], retirada: [] };
  let lavagensP1 = {}; // entrada de P1 -> lavagem do dinheiro sujo
  let p1Itens = [];        // produtos da facção (Gestão → Bonificação semanal)
  let p1Semana = null;     // situação dos P1 na semana atual (limite do que cada um pega)
  let cancelando = null;
  let agenda = [];         // ações agendadas e em andamento
  let itensOpcoes = [];    // itens já conhecidos: [{ nome, custo, perde, fabricado }]
  let nomesFeitos = [];    // nomes das ações já registradas (sugestões do agendamento)
  let agEditando = null;   // agendamento em edição no formulário
  let fechando = null;
  let escalando = null;
  let membros = [];        // opções: [{ id, nome, usuario, cadastrado }]

  const pode = (p) => BD.pode(perfil, p);
  const permissaoDe = { acao: 'registrar_acao', p1: 'registrar_p1' };
  const tabelaDe = { acao: 'acoes', p1: 'metas_p1', retirada: 'p1_retiradas' };
  const pctTexto = (x) => `${(Math.round(Number(x || 0) * 1000) / 10).toLocaleString('pt-BR')}%`;

  // Valor digitado (aceita 1.000.000 ou 1000000,50).
  function lerValor(texto) {
    const t = String(texto || '').trim().replace(/\s|R\$|\$/g, '');
    if (!t) return 0;
    const n = Number(t.includes(',') ? t.replace(/\./g, '').replace(',', '.') : t.replace(/\./g, ''));
    return Number.isFinite(n) ? n : NaN;
  }
  ['fechar-valor', 'p1-valor'].forEach((id) => $(id).addEventListener('blur', (e) => {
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
    if (!abas.length) return mostrarLogin('O seu perfil não tem acesso às ações nem ao P1. Peça à liderança para ajustar o seu perfil.');
    $('usuario-registros').textContent = perfil.nome || perfil.apelido || '';
    $('usuario-registros').hidden = false;
    $('registros-login').hidden = true;
    $('registros-app').hidden = false;
    seletores.forEach((x) => x.desenhar()); // o seu nome nos chips padrão (responsável e P1)
    const { data } = await db.rpc('registros_config');
    if (data) cfg = data;
    $('acao-regra').textContent = `A escalação sai no Discord, com botões para os membros participarem até preencher as vagas. Ao terminar, feche a ação com o resultado. Bônus de ${pctTexto(cfg.percentual_acao)} sobre o dinheiro ganho, dividido igualmente entre os escalados, no pagamento da semana.`
      + (Number(cfg.meta_acao) > 0 ? ` Meta semanal de ${formatarValor(cfg.meta_acao)} por pessoa: cada um só recebe a sua parte se a soma das ações de que participou na semana atingir a meta.` : '');
    ajustarTipoP1();
    carregarMembros();
    desenharParticipantes();
    const abrirPedida = () => { const pedida = location.hash.replace('#', ''); mostrarAba(abas.includes(pedida) ? pedida : abas[0]); };
    window.addEventListener('hashchange', abrirPedida); // os botões ⚔️ Ações e 🏎️ P1 do menu
    abrirPedida();
    BD.novidades(perfil);
  }

  function mostrarAba(tipo) {
    aba = tipo;
    document.title = `${tipo === 'p1' ? 'P1' : 'Ações'} — Blue Dragons`;
    // No menu, só o botão da outra área (e só com a permissão dela).
    document.querySelector('.topo-acoes a[href="acoes.html#acao"]').hidden = tipo === 'acao' || !pode(permissaoDe.acao);
    document.querySelector('.topo-acoes a[href="acoes.html#p1"]').hidden = tipo === 'p1' || !pode(permissaoDe.p1);
    $('registro-acao').hidden = tipo !== 'acao';
    $('registro-p1').hidden = tipo !== 'p1';
    history.replaceState(null, '', '#' + tipo);
    carregar();
    if (tipo === 'acao') { carregarAgenda(); carregarItens(); carregarNomes(); }
    else { carregarP1Itens(); carregarP1Semana(); }
  }

  // ---------------------------------------------------------------- lista

  function desde() {
    const p = document.querySelector('input[name="registros-periodo"]:checked').value;
    if (p === 'semana') { const d = BD.inicioSemana(new Date()); d.setHours(0, 0, 0, 0); return d; }
    const d = new Date(); d.setHours(0, 0, 0, 0); d.setDate(d.getDate() - Number(p)); return d;
  }

  function carregar() {
    if (!aba) return;
    carregarLista(aba);
    if (aba === 'p1') carregarLista('retirada');
  }

  async function carregarLista(tipo) {
    const abaPedida = aba;
    const lista = $(`${tipo}-lista`);
    lista.innerHTML = '<p class="carregando">Carregando…</p>';
    let q = db.from(tabelaDe[tipo]).select('*').gte('criado_em', desde().toISOString()).order('criado_em', { ascending: false }).limit(500);
    if (!$('registros-canceladas').checked) q = q.eq('cancelada', false);
    const { data, error } = await q;
    if (abaPedida !== aba) return;
    if (error) { lista.innerHTML = `<p class="status erro">${esc(BD.mensagemErro(error))}</p>`; return; }
    registros[tipo] = data || [];
    if (tipo === 'p1' && registros.p1.length) {
      // Sem permissão para ver a fila, a lista vem vazia e a situação não aparece. Em blocos, para a URL não ficar longa.
      const ids = registros.p1.map((r) => r.id);
      const blocos = [];
      for (let i = 0; i < ids.length; i += 100) blocos.push(ids.slice(i, i + 100));
      const res = await Promise.all(blocos.map((b) => db.from('lavagens').select('meta_p1_id, numero, status').in('meta_p1_id', b).order('numero')));
      if (abaPedida !== aba) return;
      lavagensP1 = {};
      res.forEach((x) => (x.data || []).forEach((l) => { lavagensP1[l.meta_p1_id] = l; }));
    }
    desenhar(tipo);
  }

  // Registro cancelado (ação ou P1): só o DEV pode excluir de vez (o banco confere).
  const botaoExcluir = (tipo, r) => (r.cancelada && perfil.dev
    ? `<button type="button" class="botao-perigo botao-pequeno" data-excluir="${esc(r.id)}" data-excluir-tipo="${tipo}">🗑️ Excluir</button>` : '');

  function cartao(tipo, r) {
    if (tipo === 'retirada') return cartaoRetirada(r);
    const cancelar = !r.cancelada && pode('gerenciar_registros')
      ? `<button type="button" class="botao-perigo botao-pequeno" data-cancelar="${esc(r.id)}">✖ Cancelar</button>` : '';
    const linhas = tipo === 'acao'
      ? `<strong>${esc(r.nome)}</strong> ${r.vitoria ? '<span class="etiqueta ativo">🏆 Vitória</span>' : r.empate ? '<span class="etiqueta pendente">🤝 Empate</span>' : '<span class="etiqueta inativo">💀 Derrota</span>'}`
      : `<strong>Entrada de P1</strong>${r.p1_nome ? ` — 🏎️ ${esc(r.p1_nome)}` : ''}`;
    // O responsável (o indicado, ou quem registrou) entra na divisão; nos registros novos ele já é o primeiro da lista.
    const resp = r.responsavel_nome || r.vendedor_nome;
    const part = (r.participantes || []).slice();
    if (tipo === 'acao' && !part.some((x) => semAcento(x.nome) === semAcento(resp))) part.unshift({ nome: resp });
    const parte = part.length ? Math.round(Number(r.bonus) / part.length) : Number(r.bonus);
    const corpo = tipo === 'p1'
      ? `${r.itens_pegos ? `<p>📥 <strong>Pegos:</strong> ${esc(r.itens_pegos)}</p>` : ''}${r.itens_perdidos ? `<p>📤 <strong>Perdidos:</strong> ${esc(r.itens_perdidos)}</p>` : ''}${(r.itens || []).length ? `<p>📦 ${r.itens.map((x) => `${esc(x.nome)}: usou ${numero(x.usados)}, perdeu ${numero(x.perdidos)}`).join(' · ')}</p>` : ''}`
      : `<p>👥 <strong>Participantes (${part.length}):</strong> ${part.map((x, i) => esc(x.nome) + (i === 0 ? ' 👑' : '')).join(', ')}</p>`;
    return `<article class="registro-cartao${r.cancelada ? ' cancelado' : ''}">
      <header>
        <span>#${esc(r.numero)} · ${linhas}</span>
        <span>${cancelar}${botaoExcluir(tipo, r)}</span>
      </header>
      ${corpo}
      <p>💰 ${tipo === 'acao' ? 'Ganho' : 'Dinheiro sujo'}: <strong>${formatarValor(r.valor)}</strong>${tipo === 'p1' ? ` − lavagem ${numero(r.percentual_lavagem || 0)}% = ${formatarValor(Math.round(Number(r.valor) * (100 - Number(r.percentual_lavagem || 0)) / 100))} limpo${Number(r.custo_itens) > 0 ? ` − itens ${formatarValor(r.custo_itens)}` : ''}` : ''} · 🎁 bônus ${formatarValor(r.bonus)} (${pctTexto(r.percentual)})${tipo === 'acao' && part.length > 1 ? ` ÷ ${part.length} = <strong>${formatarValor(parte)}</strong> cada` : ''}</p>
      ${tipo === 'acao' && (r.itens || []).length ? `<p>🎒 ${r.itens.map((x) => `${Number(x.quantidade).toLocaleString('pt-BR')}× ${esc(x.nome)}${x.perdidos == null ? '' : ` (${Number(x.perdidos) ? `${Number(x.perdidos).toLocaleString('pt-BR')} perdido(s)` : 'nada perdido'})`}`).join(', ')} · custo ${formatarValor(r.custo)} · ${lucroTexto(Number(r.valor) - Number(r.custo))}</p>` : ''}
      ${r.observacao ? `<p class="dica">📝 ${esc(r.observacao)}</p>` : ''}
      ${tipo === 'p1' ? `<p>🏦 Depositar no painel: <strong>${formatarValor(Math.round(Number(r.valor) * (100 - Number(r.percentual_lavagem || 0)) / 100))}</strong>${lavagemTexto(r)}</p>` : ''}
      ${tipo === 'p1' ? `<p class="dica">🎁 Bônus para ${esc(r.p1_nome || r.vendedor_nome)}</p>` : ''}
      <p class="dica">${tipo === 'acao' ? `👑 Responsável ${esc(resp)}${r.responsavel_nome ? ` · 👤 registrado por ${esc(r.vendedor_nome)}` : ''}` : `👤 Registrado por ${esc(r.vendedor_nome)}`} · ${esc(BD.dataHoraBR(r.criado_em))}${r.cancelada ? ` · ✖ cancelado${r.cancelada_por ? ' por ' + esc(r.cancelada_por) : ''}${r.cancelada_motivo ? ': ' + esc(r.cancelada_motivo) : ''}` : ''}</p>
    </article>`;
  }

  // Situação do dinheiro sujo da entrada na fila de lavagem (só para quem vê a fila).
  function lavagemTexto(r) {
    const l = lavagensP1[r.id];
    if (!l) return '';
    const etapa = { fila: '⏳ na fila', lavando: '🫧 lavando', secando: '🫧 lavando', concluida: '✅ lavado (baixa dada)', cancelada: '✖ cancelada' }[l.status] || l.status;
    return ` · lavagem #${esc(l.numero)}: ${etapa}`;
  }

  function cartaoRetirada(r) {
    return `<article class="registro-cartao${r.cancelada ? ' cancelado' : ''}">
      <header>
        <span>#${esc(r.numero)} · <strong>Retirada de itens</strong> — 🏎️ ${esc(r.p1_nome)}</span>
        <span>${!r.cancelada && pode('gerenciar_registros') ? `<button type="button" class="botao-perigo botao-pequeno" data-cancelar="${esc(r.id)}" data-cancelar-tipo="retirada">✖ Cancelar</button>` : ''}${botaoExcluir('retirada', r)}</span>
      </header>
      <p>📦 ${(r.itens || []).map((x) => `${Number(x.quantidade).toLocaleString('pt-BR')}× ${esc(x.nome)} (${formatarValor(x.preco)})`).join(', ')}</p>
      <p>💸 Custo: <strong>${formatarValor(r.valor)}</strong></p>
      ${r.observacao ? `<p class="dica">📝 ${esc(r.observacao)}</p>` : ''}
      <p class="dica">👤 Registrado por ${esc(r.vendedor_nome)} · ${esc(BD.dataHoraBR(r.criado_em))}${r.cancelada ? ` · ✖ cancelado${r.cancelada_por ? ' por ' + esc(r.cancelada_por) : ''}${r.cancelada_motivo ? ': ' + esc(r.cancelada_motivo) : ''}` : ''}</p>
    </article>`;
  }

  const lucroTexto = (v) => (v < 0 ? `📉 prejuízo <strong>${formatarValor(-v)}</strong>` : `📈 lucro <strong>${formatarValor(v)}</strong>`);

  function desenhar(tipo) {
    const lista = registros[tipo];
    $(`${tipo}-lista`).innerHTML = lista.length ? lista.map((r) => cartao(tipo, r)).join('') : '<p class="vazio">Nenhum registro no período.</p>';
    const validos = lista.filter((r) => !r.cancelada);
    const soma = (k) => validos.reduce((s, r) => s + Number(r[k] || 0), 0);
    if (tipo === 'retirada') {
      $('retirada-resumo-lista').textContent = validos.length ? `· ${validos.length} registro(s) · custo ${formatarValor(soma('valor'))}` : '';
      return;
    }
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

  // ---- itens usados: uma linha por item (escolher um conhecido ou digitar novo), a quantidade e o custo por unidade.
  // Ao agendar, marca-se em quais resultados o item é perdido; ao fechar, os perdidos vêm preenchidos pelo resultado.
  const RESULTADOS = [['vitoria', '🏆 Vitória'], ['empate', '🤝 Empate'], ['derrota', '💀 Derrota']];
  const todosResultados = () => RESULTADOS.map(([r]) => r);
  const resultadoEscolhido = () => (document.querySelector('input[name="acao-resultado"]:checked') || {}).value;
  const itemConhecido = (nome) => itensOpcoes.find((x) => semAcento(x.nome) === semAcento(nome));

  async function carregarItens() {
    const { data, error } = await db.rpc('acao_itens_opcoes');
    if (error) return;
    itensOpcoes = data || [];
    $('lista-itens-acao').innerHTML = itensOpcoes.map((x) => `<option value="${esc(x.nome)}">${x.fabricado ? '🧰 fabricação própria' : ''}</option>`).join('');
  }

  function adicionarItem(caixa, x) {
    const linha = document.createElement('div');
    const fechar = caixa.id === 'fechar-itens';
    const perde = (x && x.perde) || todosResultados();
    linha.className = `linha-item${fechar ? ' linha-item-fechar' : ''}`;
    linha.dataset.perde = perde.join(',');
    linha.innerHTML = `<input type="text" class="item-nome" list="lista-itens-acao" maxlength="60" placeholder="Item (ex.: Colete)" value="${esc((x && x.nome) || '')}" autocomplete="off" aria-label="Item">
      <input type="number" class="item-quantidade" min="1" max="999999" step="1" value="${esc(String((x && x.quantidade) || 1))}" aria-label="Quantidade">
      ${fechar ? '<input type="number" class="item-perdidos" min="0" max="999999" step="1" autocomplete="off" aria-label="Quantidade perdida">' : ''}
      <input type="text" class="item-custo" inputmode="numeric" maxlength="18" placeholder="0" value="${x ? esc(Number(x.custo || 0).toLocaleString('pt-BR')) : ''}" autocomplete="off" aria-label="Custo por unidade">
      <button type="button" class="botao-perigo botao-pequeno" data-item-remover aria-label="Remover item">×</button>
      ${fechar ? '' : `<div class="item-perde" role="group" aria-label="Resultados em que o item é perdido"><span>Perde em:</span>${RESULTADOS.map(([r, t]) => `<label><input type="checkbox" value="${r}" ${perde.includes(r) ? 'checked' : ''}><span>${t}</span></label>`).join('')}</div>`}`;
    caixa.appendChild(linha);
    if (fechar) preencherPerdidos(linha);
    return linha;
  }

  const perdeEm = (l) => (l.querySelector('.item-perde')
    ? [...l.querySelectorAll('.item-perde input:checked')].map((c) => c.value) : l.dataset.perde.split(',').filter(Boolean));

  // Fechamento: perdeu tudo ou nada, conforme o resultado; quem já ajustou o número à mão fica como está.
  function preencherPerdidos(l) {
    const resultado = resultadoEscolhido();
    if (!resultado || l.dataset.ajustado) return;
    l.querySelector('.item-perdidos').value = perdeEm(l).includes(resultado) ? l.querySelector('.item-quantidade').value : 0;
  }

  function preencherItens(id, lista) {
    $(id).innerHTML = '';
    (lista || []).forEach((x) => adicionarItem($(id), x));
    mostrarCustos(id);
  }

  function lerItens(id) {
    const lista = [];
    $(id).querySelectorAll('.linha-item').forEach((l) => {
      const nome = l.querySelector('.item-nome').value.replace(/\s+/g, ' ').trim();
      if (!nome) return;
      const quantidade = Number(l.querySelector('.item-quantidade').value);
      if (!Number.isInteger(quantidade) || quantidade < 1 || quantidade > 999999) throw new Error(`A quantidade de "${nome}" deve ser um número inteiro de 1 a 999.999.`);
      const custo = lerValor(l.querySelector('.item-custo').value);
      if (l.querySelector('.item-custo').value.trim() === '' || !(custo >= 0)) throw new Error(`Informe o custo de "${nome}" (0 se não tiver).`);
      if (lista.some((x) => semAcento(x.nome) === semAcento(nome))) throw new Error(`O item "${nome}" está repetido.`);
      if (id === 'acao-itens') { lista.push({ nome, quantidade, custo, perde: perdeEm(l) }); return; }
      const perdidos = Number(l.querySelector('.item-perdidos').value);
      if (l.querySelector('.item-perdidos').value === '' || !Number.isInteger(perdidos) || perdidos < 0 || perdidos > quantidade) {
        throw new Error(`Os perdidos de "${nome}" devem ser um número inteiro de 0 a ${quantidade}.`);
      }
      lista.push({ nome, quantidade, custo, perdidos });
    });
    return lista;
  }

  // Custo do que é perdido: em cada resultado, ao agendar; no fechamento, com o lucro ou prejuízo e o bônus de cada um.
  function mostrarCustos(id) {
    const linhas = [...$(id).querySelectorAll('.linha-item')].filter((l) => l.querySelector('.item-nome').value.trim());
    const somar = (qtd) => linhas.reduce((s, l) => s + (lerValor(l.querySelector('.item-custo').value) * qtd(l) || 0), 0);
    if (id === 'acao-itens') {
      const custos = RESULTADOS.map(([r, t]) => [t, somar((l) => (perdeEm(l).includes(r) ? Number(l.querySelector('.item-quantidade').value) : 0))]);
      $('acao-itens-total').textContent = custos.some(([, c]) => c > 0) ? `💸 Custo previsto: ${custos.map(([t, c]) => `${t} ${formatarValor(c)}`).join(' · ')}` : '';
      return;
    }
    const custo = somar((l) => Number(l.querySelector('.item-perdidos').value));
    const valor = Math.round(lerValor($('fechar-valor').value) || 0);
    const pessoas = fechando ? fechando.escalados.length : 1;
    const bonus = Math.round(valor * Number(cfg.percentual_acao || 0));
    $('fechar-resumo').innerHTML = `💸 Itens perdidos ${formatarValor(custo)} · ${lucroTexto(valor - custo)}`
      + (bonus > 0 ? `<br>🎁 Bônus ${formatarValor(bonus)} ÷ ${pessoas} = ${formatarValor(Math.round(bonus / pessoas))} para cada${esc(metaTexto(cfg.meta_acao))}` : '');
  }

  document.querySelectorAll('[data-item-adicionar]').forEach((b) => b.addEventListener('click', () => {
    adicionarItem($(b.dataset.itemAdicionar)).querySelector('.item-nome').focus();
  }));
  ['acao-itens', 'fechar-itens'].forEach((id) => {
    const caixa = $(id);
    caixa.addEventListener('click', (e) => {
      const b = e.target.closest('[data-item-remover]');
      if (!b) return;
      b.closest('.linha-item').remove();
      mostrarCustos(id);
    });
    caixa.addEventListener('input', (e) => {
      const l = e.target.closest('.linha-item');
      if (e.target.classList.contains('item-perdidos')) l.dataset.ajustado = '1';
      if (e.target.classList.contains('item-quantidade') && id === 'fechar-itens') preencherPerdidos(l);
      mostrarCustos(id);
    });
    // Item conhecido: traz o último custo e em quais resultados é perdido.
    caixa.addEventListener('change', (e) => {
      if (!e.target.classList.contains('item-nome')) return;
      const igual = itemConhecido(e.target.value.trim());
      if (!igual) return;
      e.target.value = igual.nome;
      const l = e.target.closest('.linha-item');
      const custo = l.querySelector('.item-custo');
      l.dataset.perde = igual.perde.join(',');
      l.querySelectorAll('.item-perde input').forEach((c) => { c.checked = igual.perde.includes(c.value); });
      if (id === 'fechar-itens') preencherPerdidos(l);
      if (!custo.value.trim()) custo.value = Number(igual.custo || 0).toLocaleString('pt-BR');
      mostrarCustos(id);
    });
  });
  $('fechar-valor').addEventListener('input', () => mostrarCustos('fechar-itens'));
  // Trocou o resultado: recalcula os perdidos de todos os itens.
  document.querySelectorAll('input[name="acao-resultado"]').forEach((r) => r.addEventListener('change', () => {
    $('fechar-itens').querySelectorAll('.linha-item').forEach((l) => { delete l.dataset.ajustado; preencherPerdidos(l); });
    mostrarCustos('fechar-itens');
  }));

  // ---- nomes já usados (ações registradas e agendadas), sem repetir por maiúscula ou acento
  function nomesConhecidos() {
    const mapa = new Map();
    nomesFeitos.concat(agenda.map((a) => a.nome)).forEach((n) => { if (!mapa.has(semAcento(n))) mapa.set(semAcento(n), n); });
    return [...mapa.values()].sort((a, b) => a.localeCompare(b, 'pt-BR'));
  }
  const mostrarNomes = () => { $('lista-nomes-acao').innerHTML = nomesConhecidos().map((n) => `<option value="${esc(n)}"></option>`).join(''); };

  async function carregarNomes() {
    const { data, error } = await db.from('acoes').select('nome').eq('cancelada', false).order('criado_em', { ascending: false }).limit(1000);
    if (error) return;
    nomesFeitos = data.map((x) => x.nome);
    mostrarNomes();
  }

  // Nome já usado: mantém a mesma escrita.
  $('acao-nome').addEventListener('change', (e) => {
    const digitado = semAcento(e.target.value.replace(/\s+/g, ' ').trim());
    const igual = !agEditando && nomesConhecidos().find((n) => semAcento(n) === digitado);
    if (igual) e.target.value = igual;
  });

  // ---- ações agendadas e em andamento
  async function carregarAgenda() {
    const { data, error } = await db.rpc('agendamentos_lista');
    if (error) { $('agenda-lista').innerHTML = `<p class="status erro">${esc(BD.mensagemErro(error))}</p>`; return; }
    const nomesAntes = agenda.map((a) => a.nome).join('|');
    agenda = data.lista || [];
    if (agenda.map((a) => a.nome).join('|') !== nomesAntes) mostrarNomes(); // só quando muda: não fecha a lista aberta
    $('agenda-aviso').hidden = data.canal;
    $('agenda-aviso').textContent = '⚠️ O canal de escalações ainda não foi configurado (Painel → DEV): nada é postado no Discord.';
    $('agenda-lista').innerHTML = agenda.length ? agenda.map(cartaoAgenda).join('') : '<p class="vazio">Nenhuma ação agendada.</p>';
  }

  function cartaoAgenda(a) {
    const cheia = a.escalados.length >= a.vagas;
    const botao = (acao, texto, classe) => `<button type="button" class="${classe || 'botao'} botao-pequeno" data-agenda="${acao}" data-id="${esc(a.id)}">${texto}</button>`;
    const situacao = a.status === 'andamento' ? '<span class="etiqueta pendente">⚔️ Aguardando resultado</span>'
      : cheia ? '<span class="etiqueta pendente">🔒 Vagas preenchidas</span>' : '<span class="etiqueta ativo">🟢 Inscrições abertas</span>';
    return `<article class="registro-cartao">
      <header><span>#${esc(a.numero)} · <strong>${esc(a.nome)}</strong> ${situacao}</span><span>🕒 ${a.agora ? 'Agora · ' : ''}${esc(BD.dataHoraBR(a.inicio_em))}</span></header>
      <p>👥 <strong>Escalados (${a.escalados.length}/${esc(a.vagas)})</strong></p>
      <div class="participantes-escolhidos">${a.escalados.map((x) => `<span class="participante-chip${x.responsavel ? ' participante-responsavel' : ''}">${x.responsavel ? '👑 ' : ''}${esc(x.nome)}${a.pode && !x.responsavel
        ? `<button type="button" data-agenda="tirar" data-id="${esc(a.id)}" data-escalado="${esc(x.id)}" aria-label="Tirar ${esc(x.nome)}">✕</button>` : ''}</span>`).join('')}</div>
      ${a.itens.length ? `<p>🎒 ${a.itens.map((x) => `${Number(x.quantidade).toLocaleString('pt-BR')}× ${esc(x.nome)}`).join(', ')}</p>` : ''}
      ${a.observacao ? `<p class="dica">📝 ${esc(a.observacao)}</p>` : ''}
      <p class="dica">👑 Responsável ${esc(a.responsavel.nome)} · 👤 agendada por ${esc(a.vendedor_nome)}${a.postada ? ' · 📣 postada no Discord' : ''}</p>
      ${a.erro ? `<p class="status erro">⚠️ ${esc(a.erro)}</p>` : ''}
      ${a.pode ? `<div class="agenda-botoes">
        ${a.status === 'aberta' ? botao('iniciar', '▶️ Iniciar') : ''}${botao('fechar', '🏁 Fechar com resultado', 'botao-sucesso')}
        ${cheia ? '' : botao('incluir', '➕ Incluir pessoa')}${botao('editar', '✏️ Editar')}${botao('cancelar', '✖ Cancelar', 'botao-perigo')}</div>` : ''}
    </article>`;
  }

  $('agenda-atualizar').addEventListener('click', carregarAgenda);
  // As inscrições chegam pelo Discord: atualiza sozinho enquanto a aba está aberta.
  setInterval(() => { if (aba === 'acao' && !document.hidden) carregarAgenda(); }, 20000);

  $('agenda-lista').addEventListener('click', async (e) => {
    const b = e.target.closest('[data-agenda]');
    const a = b && agenda.find((x) => x.id === b.dataset.id);
    if (!a) return;
    const acao = b.dataset.agenda;
    if (acao === 'editar') return editar(a);
    if (acao === 'fechar') return abrirFechar(a);
    if (acao === 'cancelar') return abrirCancelar('agenda', a);
    if (acao === 'incluir') {
      escalando = a;
      seletorEscalar.limpar();
      $('escalar-titulo').textContent = `Incluir em ${a.nome}`;
      erro('escalar-erro', '');
      BD.abrirModal($('modal-escalar'), $('escalar-pessoa-busca'));
      return;
    }
    b.disabled = true;
    const { error } = acao === 'iniciar' ? await db.rpc('iniciar_acao', { p_id: a.id })
      : await db.rpc('escalar_pessoa', { p_id: a.id, p_escalado: Number(b.dataset.escalado) });
    b.disabled = false;
    if (error) BD.toast(BD.mensagemErro(error), 'erro');
    else if (acao === 'iniciar') BD.toast('⚔️ Ação iniciada: inscrições encerradas.', 'ok');
    carregarAgenda();
  });

  $('form-escalar').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!escalando) return;
    const pessoa = seletorEscalar.lista[0];
    if (!pessoa) return erro('escalar-erro', 'Escolha quem entra na escalação.');
    $('escalar-confirmar').disabled = true;
    const { error } = await db.rpc('escalar_pessoa', { p_id: escalando.id, p_membro: pessoa });
    $('escalar-confirmar').disabled = false;
    if (error) return erro('escalar-erro', BD.mensagemErro(error));
    BD.fecharModal($('modal-escalar'));
    carregarAgenda();
  });

  document.querySelectorAll('[data-fechar-modal]').forEach((b) => b.addEventListener('click', () => BD.fecharModal(b.closest('.modal-fundo'))));

  // ---- agendar / editar
  const quando = () => document.querySelector('input[name="acao-quando"]:checked').value; // agora, data ou feita (já aconteceu)
  const quandoData = () => quando() === 'data';
  const textoSalvar = () => (agEditando ? '💾 Salvar alterações' : quando() === 'feita' ? '🏁 Continuar para o resultado' : '📅 Agendar ação');
  // Já aconteceu: sem vagas nem planejamento; os itens e a observação vão no quadro do resultado.
  function ajustarQuando() {
    const feita = quando() === 'feita';
    $('acao-data-campo').hidden = quando() === 'agora';
    $('acao-data-opcional').textContent = feita ? '(horário de Brasília; desta semana. Vazio = agora)' : '(horário de Brasília)';
    ['acao-vagas-campo', 'acao-planejamento'].forEach((id) => { $(id).hidden = feita; });
    $('acao-feita-dica').hidden = !feita;
    $('acao-regra').hidden = feita;
    $('acao-responsavel-dica').textContent = feita ? '(clique no nome para escolher outro; se você também participou, inclua-se nos participantes)'
      : '(clique no nome para escolher outro; nesse caso quem agenda só participa se clicar em Participar no Discord)';
    $('acao-participantes-rotulo').textContent = feita ? 'Quem participou' : 'Já escalados';
    $('acao-participantes-dica').textContent = feita ? '(o bônus é dividido entre todos)' : '(opcional; os outros entram pelo Discord)';
    if (!agEditando) $('form-acao-titulo').textContent = feita ? '🏁 Registrar ação já feita' : '📅 Agendar ação';
    $('acao-salvar').textContent = textoSalvar();
  }
  document.querySelectorAll('input[name="acao-quando"]').forEach((r) => r.addEventListener('change', ajustarQuando));
  ajustarQuando();

  function modoEdicao(a) {
    agEditando = a;
    $('form-acao-titulo').textContent = a ? `✏️ Editar ação #${a.numero}` : '📅 Agendar ação';
    $('acao-salvar').textContent = textoSalvar();
    $('acao-quando-feita').hidden = !!a; // a já agendada se fecha pelo quadro
    $('acao-desistir').hidden = !a;
    $('acao-participantes-campo').hidden = !!a; // na edição, a escalação muda pelo quadro
  }

  function limparFormulario() {
    $('form-acao').reset();
    modoEdicao(null);
    seletorResponsavel.limpar();
    seletorParticipantes.limpar();
    preencherItens('acao-itens', []);
    ajustarQuando();
    erro('acao-erro', '');
  }
  $('acao-desistir').addEventListener('click', limparFormulario);

  function editar(a) {
    limparFormulario();
    modoEdicao(a);
    $('acao-nome').value = a.nome;
    $('acao-vagas').value = a.vagas;
    document.querySelector(`input[name="acao-quando"][value="${a.agora ? 'agora' : 'data'}"]`).checked = true;
    ajustarQuando();
    // "2026-12-28 21:30" no horário de Brasília → formato do campo
    if (!a.agora) $('acao-data').value = new Date(a.inicio_em).toLocaleString('sv-SE', { timeZone: 'America/Sao_Paulo' }).slice(0, 16).replace(' ', 'T');
    seletorResponsavel.lista = [{ ...a.responsavel }];
    seletorResponsavel.desenhar();
    preencherItens('acao-itens', a.itens);
    $('acao-observacao').value = a.observacao || '';
    $('form-acao').scrollIntoView({ behavior: 'smooth', block: 'start' });
  }

  $('form-acao').addEventListener('submit', async (e) => {
    e.preventDefault();
    const nome = $('acao-nome').value.trim();
    const vagas = Number($('acao-vagas').value);
    let itens;
    if (nome.length < 2) return erro('acao-erro', 'Informe o nome da ação.');
    if (quando() === 'feita') return continuarFeita(nome);
    if (!Number.isInteger(vagas) || vagas < 1 || vagas > 100) return erro('acao-erro', 'Informe de 1 a 100 vagas.');
    if (quandoData() && !$('acao-data').value) return erro('acao-erro', 'Informe a data e a hora, ou escolha "Agora".');
    try { itens = lerItens('acao-itens'); } catch (x) { return erro('acao-erro', x.message); }
    erro('acao-erro', '');
    const dados = {
      p_nome: nome, p_vagas: vagas, p_itens: itens, p_observacao: $('acao-observacao').value.trim() || null,
      p_quando: quandoData() ? `${$('acao-data').value.slice(0, 16)}:00-03:00` : null, // horário de Brasília
      p_responsavel: responsavel(),
    };
    $('acao-salvar').disabled = true;
    // Na edição, tirar o responsável do campo volta para você (como o campo mostra).
    const { data, error } = agEditando
      ? await db.rpc('editar_agendamento', { ...dados, p_id: agEditando.id, p_responsavel: responsavel() || { id: meuId(), nome: perfil.nome || perfil.apelido } })
      : await db.rpc('agendar_acao', { ...dados, p_participantes: seletorParticipantes.lista });
    $('acao-salvar').disabled = false;
    if (error) return erro('acao-erro', BD.mensagemErro(error));
    BD.toast(agEditando ? 'Agendamento atualizado.' : data.postada ? `📣 Ação #${data.numero} agendada e escalação postada no Discord.`
      : `📅 Ação #${data.numero} agendada.${data.erro ? ' ' + data.erro : ' A escalação ainda não saiu no Discord.'}`, 'ok');
    limparFormulario();
    carregarAgenda();
    carregarItens();
  });

  // ---- já aconteceu: abre o quadro do resultado sem agendamento; o registro só é feito ao confirmar
  // Segunda-feira desta semana no horário de Brasília ("2026-12-28"), qualquer que seja o fuso do computador.
  function segundaBR() {
    const d = new Date(`${new Date().toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' })}T12:00:00Z`);
    d.setUTCDate(d.getUTCDate() - ((d.getUTCDay() + 6) % 7));
    return d.toISOString().slice(0, 10);
  }
  function continuarFeita(nome) {
    const data = $('acao-data').value ? `${$('acao-data').value.slice(0, 16)}:00-03:00` : null; // horário de Brasília
    let itens;
    if (data && new Date(data) > new Date()) return erro('acao-erro', 'Esta data ainda não chegou. Para uma ação futura, use "Data específica".');
    if (data && data.slice(0, 10) < segundaBR()) return erro('acao-erro', 'Só dá para registrar ações desta semana. Para contar uma mais antiga nesta semana, deixe a data vazia.');
    try { itens = lerItens('acao-itens'); } catch (x) { return erro('acao-erro', x.message); } // digitados antes de trocar para "Já aconteceu"
    erro('acao-erro', '');
    const r = responsavel() || { id: meuId(), nome: perfil.nome || perfil.apelido || 'Você' };
    const outros = seletorParticipantes.lista.filter((x) => (x.id ? x.id !== r.id : semAcento(x.nome) !== semAcento(r.nome)));
    abrirFechar({
      feita: { p_nome: nome, p_quando: data, p_responsavel: responsavel(), p_participantes: outros },
      nome, itens, observacao: $('acao-observacao').value.trim(), escalados: [{ ...r, responsavel: true }, ...outros],
    });
  }

  // ---- fechar com o resultado
  function abrirFechar(a) {
    fechando = a;
    $('form-fechar-acao').reset();
    $('fechar-acao-titulo').textContent = `🏁 Fechar ${a.nome}`;
    $('fechar-escalados').textContent = `👥 ${a.escalados.map((x) => x.nome + (x.responsavel ? ' 👑' : '')).join(', ')}. O bônus é dividido entre estas pessoas: ${a.feita ? 'se faltou alguém, volte e ajuste os participantes' : 'se alguém faltou, volte e tire da escalação antes'}.`;
    $('fechar-observacao').value = a.observacao || '';
    preencherItens('fechar-itens', a.itens);
    erro('fechar-erro', '');
    BD.abrirModal($('modal-fechar-acao'));
  }

  $('form-fechar-acao').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!fechando) return;
    const resultado = document.querySelector('input[name="acao-resultado"]:checked');
    const valor = lerValor($('fechar-valor').value);
    let itens;
    if (!resultado) return erro('fechar-erro', 'Informe se foi vitória, empate ou derrota.');
    if (!(valor >= 0)) return erro('fechar-erro', 'Dinheiro ganho inválido.');
    try { itens = lerItens('fechar-itens'); } catch (x) { return erro('fechar-erro', x.message); }
    erro('fechar-erro', '');
    $('fechar-confirmar').disabled = true;
    const { feita } = fechando;
    const final = { p_resultado: resultado.value, p_valor: valor, p_itens: itens, p_observacao: $('fechar-observacao').value.trim() || null };
    const { data, error } = feita ? await db.rpc('registrar_acao_feita', { ...feita, ...final })
      : await db.rpc('fechar_acao', { ...final, p_id: fechando.id });
    $('fechar-confirmar').disabled = false;
    if (error) return erro('fechar-erro', BD.mensagemErro(error));
    BD.fecharModal($('modal-fechar-acao'));
    if (feita || (agEditando && agEditando.id === fechando.id)) limparFormulario();
    fechando = null;
    carregarNomes();
    BD.toast(`⚔️ Ação #${data.numero} registrada${Number(data.bonus) > 0 ? ` · bônus ${formatarValor(data.bonus)}${Number(data.participantes) > 1 ? ` ÷ ${data.participantes} = ${formatarValor(data.parte)} cada` : ''}` : ''}.`, 'ok');
    carregarAgenda();
    carregarItens();
    carregar();
  });

  // ---- P1: conta de itens. Retirada: o P1 pega produtos da facção, até o limite da semana. Entrada: o dinheiro sujo e quantos
  // itens (dos que estão com ele) foram usados e perdidos. O que sobra fica com ele e sai no relatório como falta de prestação de contas.
  const tipoP1 = () => document.querySelector('input[name="p1-tipo"]:checked').value;
  const numero = (n) => Number(n).toLocaleString('pt-BR');

  function pessoaP1() {
    const p1 = p1Escolhido();
    return (p1 && p1Semana && p1Semana.pessoas.find((x) => (p1.id && x.id ? x.id === p1.id : semAcento(x.nome) === semAcento(p1.nome)))) || null;
  }
  const emMaos = () => ((pessoaP1() || {}).itens || []).filter((x) => Number(x.saldo) > 0);
  const opcoesP1 = (lista) => (lista === 'retirados'
    ? p1Itens.map((x) => ({ id: x.id, texto: `${x.nome} — ${formatarValor(x.preco)}` }))
    : emMaos().map((x) => ({ id: x.id, texto: `${x.nome} — tem ${numero(x.saldo)}` })));

  async function carregarP1Itens() {
    const { data, error } = await db.from('p1_itens').select('id, nome, preco').eq('ativo', true).order('ordem').order('nome');
    if (error) return erro('p1-erro', BD.mensagemErro(error));
    p1Itens = data || [];
    atualizarOpcoesP1();
  }

  function adicionarP1Item(lista) {
    const linha = document.createElement('div');
    linha.className = 'linha-item linha-p1-lancamento';
    linha.innerHTML = `<select aria-label="Item"></select>
      <input type="number" min="1" max="999999" step="1" inputmode="numeric" placeholder="Qtd." autocomplete="off" aria-label="Quantidade">
      <button type="button" class="botao-perigo botao-pequeno" data-p1-remover aria-label="Remover item">×</button>`;
    $(`p1-${lista}`).appendChild(linha);
    atualizarOpcoesP1();
    return linha;
  }

  // Refaz as opções dos campos de seleção, mantendo o escolhido. Trocar de P1 tira os itens que não estão com o novo.
  function atualizarOpcoesP1() {
    ['retirados', 'usados', 'perdidos'].forEach((lista) => {
      const opcoes = opcoesP1(lista);
      const linhas = [...$(`p1-${lista}`).querySelectorAll('.linha-p1-lancamento')];
      const escolhidos = linhas.map((l) => l.querySelector('select').value);
      linhas.forEach((l, i) => {
        const sel = l.querySelector('select');
        const livres = opcoes.filter((o) => o.id === escolhidos[i] || !escolhidos.includes(o.id));
        sel.innerHTML = '<option value="">Selecione o item…</option>' + livres.map((o) => `<option value="${esc(o.id)}">${esc(o.texto)}</option>`).join('');
        sel.value = livres.some((o) => o.id === escolhidos[i]) ? escolhidos[i] : '';
      });
      const botao = document.querySelector(`[data-p1-adicionar="${lista}"]`);
      botao.disabled = linhas.length >= opcoes.length;
      botao.title = opcoes.length ? '' : lista === 'retirados' ? 'Nenhum produto cadastrado (Painel → Gestão → Bonificação semanal)' : 'Este P1 não tem itens com ele';
    });
    mostrarLancamentoP1();
  }

  // Linhas de um dos campos: [{ id, quantidade }]. Linha sem item e sem quantidade é ignorada.
  function lerP1Lista(lista, conferir) {
    const itens = [];
    $(`p1-${lista}`).querySelectorAll('.linha-p1-lancamento').forEach((l) => {
      const id = l.querySelector('select').value;
      const campo = l.querySelector('input');
      const quantidade = campo.validity.badInput ? NaN : Number(campo.value || 0);
      if (!id && !campo.value && !campo.validity.badInput) return;
      if (conferir && !id) throw new Error(`Selecione o item em "Itens ${lista}".`);
      if (conferir && !(Number.isInteger(quantidade) && quantidade >= 1 && quantidade <= 999999)) throw new Error(`Informe a quantidade (número inteiro) em "Itens ${lista}".`);
      if (id) itens.push({ id, quantidade: quantidade > 0 ? quantidade : 0 });
    });
    return itens;
  }

  // Junta usados e perdidos por item e confere com o que está com o P1.
  function lerContaP1(conferir) {
    const conta = new Map();
    ['usados', 'perdidos'].forEach((lista) => lerP1Lista(lista, conferir).forEach((x) => {
      conta.set(x.id, { id: x.id, usados: 0, perdidos: 0, ...conta.get(x.id), [lista]: x.quantidade });
    }));
    return [...conta.values()].map((x) => {
      const tem = emMaos().find((i) => i.id === x.id) || { nome: 'Item', saldo: 0 };
      if (conferir && x.usados + x.perdidos > Number(tem.saldo)) throw new Error(`${tem.nome}: usados + perdidos somam ${numero(x.usados + x.perdidos)}, mas só ${numero(tem.saldo)} estão com o P1.`);
      const custo = Number(tem.saldo) > 0 ? Math.round((x.usados + x.perdidos) * Number(tem.valor) / Number(tem.saldo)) : 0;
      return { ...x, nome: tem.nome, custo, resta: Number(tem.saldo) - x.usados - x.perdidos };
    });
  }

  // O que está com o P1 e o efeito do lançamento. O banco confere de novo ao registrar.
  function mostrarLancamentoP1() {
    const p1 = p1Escolhido();
    const pessoa = pessoaP1();
    const itens = emMaos();
    $('p1-em-maos').textContent = !p1 || !p1Semana ? '' : itens.length
      ? `🎒 Com ${p1.nome}: ${itens.map((x) => `${numero(x.saldo)}× ${x.nome}`).join(', ')} (${formatarValor(pessoa.pendente)})` : `🎒 ${p1.nome} não tem itens da facção com ele.`;
    const resumo = $('p1-resumo-lancamento');
    let texto = '';
    let passou = false;
    if (tipoP1() === 'retirada') {
      const total = lerP1Lista('retirados').reduce((s, x) => s + x.quantidade * Number((p1Itens.find((p) => p.id === x.id) || {}).preco || 0), 0);
      const limite = Number(p1Semana && p1Semana.limite) || 0;
      const resta = limite - Number((pessoa && pessoa.pego) || 0);
      passou = limite > 0 && total > resta;
      texto = [total > 0 && `💸 Total ${formatarValor(total)}`,
        limite > 0 && p1 && `${passou ? '⛔ passa do limite: ' : ''}${p1.nome} ainda pode pegar ${formatarValor(Math.max(resta, 0))} de ${formatarValor(limite)} nesta semana`].filter(Boolean).join(' · ');
      $('p1-divisao').innerHTML = '';
    } else {
      const conta = lerContaP1();
      passou = conta.some((x) => x.resta < 0);
      const depois = itens.map((i) => conta.find((x) => x.id === i.id) || { nome: i.nome, resta: Number(i.saldo) }).filter((x) => x.resta !== 0);
      texto = conta.length ? `🧾 Depois desta entrada: ${depois.length ? `fica com ${depois.map((x) => (x.resta < 0 ? `⛔ ${x.nome} (passa em ${numero(-x.resta)})` : `${numero(x.resta)}× ${x.nome}`)).join(', ')}` : '✅ contas em dia'}` : '';
      const valor = lerValor($('p1-valor').value);
      // Bônus em dinheiro limpo: dinheiro sujo − lavagem de membro − custo dos itens usados e perdidos.
      const sujo = Math.round(valor > 0 ? valor : 0);
      const limpo = Math.round(sujo * (100 - Number(cfg.taxa_lavagem || 0)) / 100);
      const custo = conta.reduce((s, x) => s + x.custo, 0);
      const bonus = Math.round((limpo - custo) * Number(cfg.percentual_p1 || 0));
      const linha = (nome, v, classe) => `<li${classe ? ` class="${classe}"` : ''}><span>${nome}</span>${v}</li>`;
      $('p1-divisao').innerHTML = p1 && (sujo > 0 || custo > 0) ? [
        linha('💵 Dinheiro sujo', `<span>${formatarValor(sujo)}</span>`),
        linha(`🫧 Lavagem de membro (${numero(cfg.taxa_lavagem || 0)}%)`, `<span>− ${formatarValor(sujo - limpo)}</span>`),
        custo > 0 && linha('📦 Itens usados e perdidos', `<span>− ${formatarValor(custo)}</span>`),
        linha('🧮 Base do bônus', `<span>${limpo < custo ? '− ' : ''}${formatarValor(Math.abs(limpo - custo))}</span>`),
        bonus < 0 ? linha('⚠️ Itens custam mais que o dinheiro limpo: sai do bônus das outras entradas da semana', `<span>− ${formatarValor(-bonus)}</span>`)
          : linha(`🎁 Bônus de ${esc(p1.nome)} (${pctTexto(cfg.percentual_p1)}), pago no fechamento${esc(metaTexto(cfg.meta_p1))}`, `<span>${formatarValor(bonus)}</span>`),
        linha('🏦 Depositar no painel depois da lavagem (todo o dinheiro limpo)', `<strong>${formatarValor(limpo)}</strong>`, 'lavagem-painel'),
      ].filter(Boolean).join('') : '';
    }
    resumo.textContent = texto;
    resumo.classList.toggle('passou', passou);
  }

  function ajustarTipoP1() {
    const retirada = tipoP1() === 'retirada';
    $('p1-campos-retirada').hidden = !retirada;
    $('p1-campos-entrada').hidden = retirada;
    $('p1-salvar').textContent = retirada ? '📦 Registrar retirada' : '💵 Registrar entrada';
    $('p1-regra').textContent = retirada
      ? 'Itens que o P1 pega da facção para bater a meta. Entram como custo no relatório e ficam com ele até prestar contas.'
        + (Number(cfg.limite_itens_p1) > 0 ? ` Limite de ${formatarValor(cfg.limite_itens_p1)} por P1, por semana (segunda a domingo).` : '')
      : `Dinheiro sujo que o P1 trouxe e quantos itens usou e perdeu. Bônus de ${pctTexto(cfg.percentual_p1)}, em dinheiro limpo, sobre o que sobra depois da lavagem de membro (${numero(cfg.taxa_lavagem || 0)}%) e do custo dos itens usados e perdidos. O dinheiro sujo entra sozinho na fila de lavagem.`
        + (Number(cfg.meta_p1) > 0 ? ` Meta semanal de ${formatarValor(cfg.meta_p1)} em dinheiro sujo: só recebe se a soma das entradas da semana atingir a meta.` : '');
    if (retirada && !$('p1-retirados').children.length) adicionarP1Item('retirados');
    erro('p1-erro', '');
    mostrarLancamentoP1();
  }
  document.querySelectorAll('input[name="p1-tipo"]').forEach((i) => i.addEventListener('change', ajustarTipoP1));
  $('form-p1').addEventListener('click', (e) => {
    const mais = e.target.closest('[data-p1-adicionar]');
    if (mais) adicionarP1Item(mais.dataset.p1Adicionar).querySelector('select').focus();
    const menos = e.target.closest('[data-p1-remover]');
    if (menos) { menos.closest('.linha-p1-lancamento').remove(); atualizarOpcoesP1(); }
  });
  $('form-p1').addEventListener('input', (e) => {
    if (e.target.matches('.linha-p1-lancamento select')) atualizarOpcoesP1();
    else if (e.target.matches('.linha-p1-lancamento input, #p1-valor')) mostrarLancamentoP1();
  });

  $('form-p1').addEventListener('submit', async (e) => {
    e.preventDefault();
    const retirada = tipoP1() === 'retirada';
    const p1 = p1Escolhido();
    const valor = lerValor($('p1-valor').value);
    const observacao = $('p1-observacao').value.trim() || null;
    let itens;
    if (!p1) return erro('p1-erro', 'Informe o P1.');
    try { itens = retirada ? lerP1Lista('retirados', true) : lerContaP1(true).map(({ id, usados, perdidos }) => ({ id, usados, perdidos })); } catch (x) { return erro('p1-erro', x.message); }
    if (retirada && !itens.length) return erro('p1-erro', 'Selecione pelo menos um item e a quantidade.');
    if (!retirada && (!(valor >= 0) || (valor === 0 && !itens.length))) return erro('p1-erro', 'Informe o dinheiro sujo ganho ou os itens usados e perdidos.');
    erro('p1-erro', '');
    $('p1-salvar').disabled = true;
    const { data, error } = retirada
      ? await db.rpc('registrar_retirada_p1', { p_itens: itens, p_p1: p1, p_observacao: observacao })
      : await db.rpc('registrar_meta_p1', { p_valor: valor, p_observacao: observacao, p_p1: p1, p_itens: itens });
    $('p1-salvar').disabled = false;
    if (error) return erro('p1-erro', BD.mensagemErro(error));
    $('p1-valor').value = '';
    $('p1-observacao').value = '';
    ['retirados', 'usados', 'perdidos'].forEach((l) => { $(`p1-${l}`).innerHTML = ''; });
    seletorP1.limpar();
    ajustarTipoP1();
    BD.toast(retirada ? `📦 Retirada #${data.numero} registrada: ${formatarValor(data.valor)} para ${data.p1}.`
      : `💵 Entrada de P1 #${data.numero} registrada${Number(data.bonus) > 0 ? ` · bônus ${formatarValor(data.bonus)} para ${data.p1}` : ''}${Number(data.deposito) > 0 ? ` · ${data.lavagem ? `🫧 na fila de lavagem (#${data.lavagem})` : '⚠️ não entrou na fila de lavagem (nenhum serviço de lavagem ativo)'} · 🏦 depois, deposite ${formatarValor(data.deposito)} no painel` : ''}.`, 'ok');
    carregarP1Semana();
    carregar();
  });

  let semanaSeq = 0;
  async function carregarP1Semana() {
    const n = ++semanaSeq;
    const dias = Number(document.querySelector('input[name="p1-semana"]:checked').value);
    const dia = new Date(Date.now() - dias * 864e5).toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
    const [atual, vista] = await Promise.all([db.rpc('p1_semana'), dias ? db.rpc('p1_semana', { p_dia: dia }) : null]);
    if (n !== semanaSeq) return;
    const { data, error } = vista || atual;
    if (!atual.error) p1Semana = atual.data;
    atualizarOpcoesP1();
    if (error) { $('p1-semana-lista').innerHTML = `<p class="status erro">${esc(BD.mensagemErro(error))}</p>`; return; }
    const meta = Number(data.meta);
    const limite = Number(data.limite);
    const pct = (v, max) => Math.min(100, Math.round((Number(v) / max) * 100));
    const barra = (v, max) => (max > 0 ? `<div class="barra-progresso"><span style="width:${pct(v, max)}%"></span></div>` : '');
    const soma = (k) => data.pessoas.reduce((s, x) => s + Number(x[k]), 0);
    $('p1-semana-periodo').textContent = `· ${BD.dataBR(data.inicio)} a ${BD.dataBR(data.fim)}`;
    $('p1-semana-total').innerHTML = data.pessoas.length
      ? `💵 Dinheiro sujo ${formatarValor(soma('entregue'))} · 📦 custo dos itens ${formatarValor(soma('pego'))} · 🫧 limpo ${formatarValor(soma('limpo'))} · ${lucroTexto(soma('limpo') - soma('pego'))} · 🎁 bônus ${formatarValor(soma('bonus'))} · 🏦 depositar no painel <strong>${formatarValor(soma('limpo'))}</strong>` : '';
    $('p1-semana-lista').innerHTML = data.pessoas.length ? data.pessoas.map((x) => {
      const falta = meta - Number(x.entregue);
      return `<article class="registro-cartao">
        <header><strong>🏎️ ${esc(x.nome)}</strong>${meta > 0 ? (falta <= 0 ? '<span class="etiqueta ativo">✅ Meta batida</span>' : `<span class="etiqueta pendente">falta ${formatarValor(falta)}</span>`) : ''}</header>
        <p>💵 Entregue: <strong>${formatarValor(x.entregue)}</strong>${meta > 0 ? ` de ${formatarValor(meta)}` : ''}</p>${barra(x.entregue, meta)}
        <p>📦 Itens pegos: <strong>${formatarValor(x.pego)}</strong>${limite > 0 ? ` de ${formatarValor(limite)}` : ''}</p>${barra(x.pego, limite)}
        <p>🫧 Limpo após a lavagem: <strong>${formatarValor(x.limpo)}</strong> · ${lucroTexto(Number(x.limpo) - Number(x.pego))} · 🎁 bônus <strong>${formatarValor(x.bonus)}</strong></p>
        <p>🏦 Depositar no painel: <strong>${formatarValor(x.limpo)}</strong></p>
        ${(x.itens || []).length ? `<div class="tabela-wrap"><table class="p1-conta"><thead><tr><th>Item</th><th class="num">Pegou</th><th class="num">Usou</th><th class="num">Perdeu</th><th class="num">Com ele</th></tr></thead>
          <tbody>${x.itens.map((i) => `<tr><td>${esc(i.nome)}</td><td class="num">${numero(i.retirados)}</td><td class="num">${numero(i.usados)}</td><td class="num">${numero(i.perdidos)}</td><td class="num"><strong>${numero(i.saldo)}</strong></td></tr>`).join('')}</tbody></table></div>
        <p>${Number(x.pendente) > 0 ? `🧾 Falta prestar contas de <strong>${formatarValor(x.pendente)}</strong> em itens` : '✅ Contas em dia'}</p>` : ''}
      </article>`;
    }).join('') : '<p class="vazio">Nenhuma entrada nem item pego na semana.</p>';
  }
  document.querySelectorAll('input[name="p1-semana"]').forEach((i) => i.addEventListener('change', carregarP1Semana));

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
    },
  });
  const desenharParticipantes = () => seletorParticipantes.desenhar();
  // Padrão: você. Clicando no seu nome aparece a busca para escolher outro responsável; ✕ volta para você.
  seletorResponsavel = criarSeletor({
    prefixo: 'acao-responsavel', unico: true, aoMudar: desenharParticipantes,
    padrao: () => `<button type="button" class="participante-chip participante-responsavel participante-trocar" data-editar title="Clique para escolher outro responsável">👑 ${esc((perfil && (perfil.nome || perfil.apelido)) || 'Você')} <small>✏️ trocar</small></button>`,
  });

  // Pessoa a incluir numa escalação já agendada.
  const seletorEscalar = criarSeletor({ prefixo: 'escalar-pessoa', unico: true, excluir: () => (escalando ? escalando.escalados.map((x) => x.discord_id) : []) });

  // P1 da meta: um só; o bônus da entrada vai para ele. Padrão: você. Clicando no seu nome aparece a busca para
  // escolher outro P1; ✕ volta para você.
  const eu = () => perfil ? { id: meuId(), nome: perfil.nome || perfil.apelido || 'Você' } : null;
  const p1Escolhido = () => seletorP1.lista[0] || eu();
  const seletorP1 = criarSeletor({
    prefixo: 'p1-membro',
    unico: true,
    padrao: () => `<button type="button" class="participante-chip participante-responsavel participante-trocar" data-editar title="Clique para escolher outro P1">🏎️ ${esc((perfil && (perfil.nome || perfil.apelido)) || 'Você')} <small>✏️ trocar</small></button>`,
    aoMudar: () => { if (perfil) atualizarOpcoesP1(); },
  });

  // ---------------------------------------------------------------- cancelar

  const modalCancelar = $('modal-cancelar-registro');
  // tipo: 'acao' / 'p1' / 'retirada' (registro feito) ou 'agenda' (ação ainda não fechada)
  function abrirCancelar(tipo, r) {
    cancelando = { tipo, r };
    $('cancelar-registro-titulo').textContent = tipo === 'agenda' ? 'Cancelar ação agendada' : 'Cancelar registro';
    $('cancelar-registro-confirmar').textContent = $('cancelar-registro-titulo').textContent;
    $('cancelar-registro-info').textContent = tipo === 'agenda' ? `Ação #${r.numero} — ${r.nome}, de ${r.responsavel.nome}`
      : tipo === 'acao' ? `Ação #${r.numero} — ${r.nome} (${formatarValor(r.valor)}), de ${r.vendedor_nome}`
        : tipo === 'retirada' ? `Retirada #${r.numero} (${formatarValor(r.valor)}), por ${r.p1_nome}`
        : `Entrada de P1 #${r.numero} (${formatarValor(r.valor)}), de ${r.vendedor_nome}`;
    $('cancelar-registro-efeito').textContent = tipo === 'agenda' ? 'A mensagem do Discord mostra o cancelamento e o motivo. Nada entra no relatório.'
      : tipo === 'retirada' ? 'Deixa de contar no custo, no limite da semana e nos itens que estão com o P1.'
      : 'O registro deixa de contar no relatório e no bônus da semana.';
    $('cancelar-registro-motivo').value = '';
    erro('cancelar-registro-erro', '');
    BD.abrirModal(modalCancelar, $('cancelar-registro-motivo'));
  }
  document.addEventListener('click', (e) => {
    const b = e.target.closest('[data-cancelar]');
    const tipo = b && (b.dataset.cancelarTipo || aba);
    const r = b && registros[tipo].find((x) => x.id === b.dataset.cancelar);
    if (r) abrirCancelar(tipo, r);
  });
  $('cancelar-registro-voltar').addEventListener('click', () => BD.fecharModal(modalCancelar));
  $('form-cancelar-registro').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!cancelando) return;
    const motivo = $('cancelar-registro-motivo').value.trim();
    if (motivo.length < 3) return erro('cancelar-registro-erro', 'Informe o motivo do cancelamento.');
    $('cancelar-registro-confirmar').disabled = true;
    const { error } = cancelando.tipo === 'agenda'
      ? await db.rpc('cancelar_agendamento', { p_id: cancelando.r.id, p_motivo: motivo })
      : await db.rpc('cancelar_registro', { p_tipo: cancelando.tipo, p_id: cancelando.r.id, p_motivo: motivo });
    $('cancelar-registro-confirmar').disabled = false;
    if (error) return erro('cancelar-registro-erro', BD.mensagemErro(error));
    BD.fecharModal(modalCancelar);
    BD.toast(`${cancelando.tipo === 'agenda' ? 'Agendamento' : 'Registro'} #${cancelando.r.numero} cancelado.`, 'ok');
    if (cancelando.tipo === 'agenda') {
      if (agEditando && agEditando.id === cancelando.r.id) limparFormulario();
      carregarAgenda();
    } else {
      carregar();
      if (aba === 'p1') carregarP1Semana();
    }
    cancelando = null;
  });

  // ---------------------------------------------------------------- excluir registro cancelado (só DEV)

  let excluindo = null;
  document.addEventListener('click', (e) => {
    const b = e.target.closest('[data-excluir]');
    const r = b && registros[b.dataset.excluirTipo].find((x) => x.id === b.dataset.excluir);
    if (!r) return;
    excluindo = { tipo: b.dataset.excluirTipo, r };
    $('excluir-registro-info').textContent = `${excluindo.tipo === 'acao' ? 'Ação' : excluindo.tipo === 'p1' ? 'Entrada de P1' : 'Retirada'} #${r.numero}${excluindo.tipo === 'acao' ? ` — ${r.nome}` : ''} (${formatarValor(r.valor)}), de ${r.p1_nome || r.responsavel_nome || r.vendedor_nome}`;
    erro('excluir-registro-erro', '');
    BD.abrirModal($('modal-excluir-registro'));
  });
  $('form-excluir-registro').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!excluindo) return;
    $('excluir-registro-confirmar').disabled = true;
    const { error } = await db.rpc('excluir_registro', { p_tipo: excluindo.tipo, p_id: excluindo.r.id });
    $('excluir-registro-confirmar').disabled = false;
    if (error) return erro('excluir-registro-erro', BD.mensagemErro(error));
    BD.fecharModal($('modal-excluir-registro'));
    BD.toast(`Registro #${excluindo.r.numero} excluído.`, 'ok');
    excluindo = null;
    carregar();
  });

  iniciar();
})();
