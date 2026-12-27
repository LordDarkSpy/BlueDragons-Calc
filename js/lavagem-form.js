// Fila de lavagem: conta do serviço e o formulário de agendar/editar (usado na calculadora e na página Fabricação).
(function () {
  const { esc, formatarValor } = BD;
  const arred = (v) => Math.round(v * 100) / 100;
  const inteiro = (v) => Math.round(Math.round(v * 1e6) / 1e6); // reais inteiros, sem centavos

  // Plano nas máquinas (mesma conta do banco, _plano_maquinas): a lavagem (tipo 'lavagem', total = valor) ou o pedido
  // ('impressora', total = itens) é dividido em lotes (até a capacidade de cada máquina); cada lote vai para a máquina que
  // o termina primeiro. maquinas: [{ id, nome, tempo, capacidade, taxa }] (tempo: min a cada 10.000 / s por rodada).
  // Devolve { duracao (min / s), lotes, taxa (% efetivo da lavagem), maquinas: [{ id, nome, quantidade, duracao }] } ou null.
  BD.planoMaquinas = function (tipo, total, maquinas) {
    const lista = (maquinas || []).map((m) => ({ ...m, tempo: Number(m.tempo), cap: m.capacidade == null ? null : Number(m.capacidade), t: 0, aloc: 0 }));
    if (!lista.length) return null;
    let rest = Math.max(Number(total) || 0, 0);
    let lotes = 0;
    const tempoDe = (m, q) => (tipo === 'lavagem' ? q / 10000 * m.tempo : m.tempo);
    // Pedidos grandes: adianta as rodadas cheias que certamente cabem.
    const limitadas = lista.filter((m) => m.cap != null);
    const r = limitadas.reduce((s, m) => s + m.cap / tempoDe(m, m.cap), 0);
    const somaCap = limitadas.reduce((s, m) => s + m.cap, 0);
    if (r > 0 && rest / somaCap > 50) {
      limitadas.forEach((m) => {
        const ct = tempoDe(m, m.cap);
        const k = Math.max(Math.floor(rest / r / ct) - 1, 0);
        m.t = k * ct; m.aloc = k * m.cap; lotes += k;
      });
      rest -= limitadas.reduce((s, m) => s + m.aloc, 0);
    }
    while (rest > 1e-9) {
      let melhor = null, melhorFim = 0;
      lista.forEach((m) => {
        const fim = m.t + tempoDe(m, Math.min(m.cap ?? rest, rest));
        if (!melhor || fim < melhorFim) { melhor = m; melhorFim = fim; }
      });
      const q = Math.min(melhor.cap ?? rest, rest);
      melhor.t = melhorFim; melhor.aloc += q; rest -= q; lotes++;
    }
    const usadas = lista.filter((m) => m.aloc > 0);
    const taxaOk = usadas.every((m) => m.taxa != null);
    return {
      duracao: usadas.reduce((s, m) => Math.max(s, m.t), 0),
      lotes: Math.max(lotes, 1),
      taxa: tipo === 'lavagem' && taxaOk && Number(total) > 0 ? usadas.reduce((s, m) => s + m.aloc * Number(m.taxa) / 100, 0) / Number(total) * 100 : null,
      maquinas: usadas.map((m) => ({ id: m.id, nome: m.nome, quantidade: m.aloc, duracao: m.t })),
    };
  };

  // Máquinas de lavagem ativas (Gestão), com os valores de cada uma, e o percentual de membro. Lidos uma vez.
  let configLavagem = null;
  BD.configLavagem = async function () {
    if (!configLavagem) {
      const { data } = await BD.db.rpc('lavagem_config');
      const lista = (data && data.lista) || [];
      configLavagem = { maquinas: lista.length, lista, percentualMembro: Number((data && data.percentual_membro) || 0) };
    }
    return configLavagem;
  };
  BD.configLavagemAtual = () => configLavagem || { maquinas: 0, lista: [], percentualMembro: 0 };
  // Plano da lavagem com as máquinas dadas (padrão: todas, como se estivessem livres).
  BD.planoLavagem = (valor, lista = BD.configLavagemAtual().lista) => BD.planoMaquinas('lavagem', valor, lista);

  // Taxa cobrada do cliente: parceria ou pista. O membro paga o percentual da Gestão, no mínimo o custo (na conta).
  BD.taxaClienteServico = (produto, tipo) => Number((tipo === 'parceria' && produto.permite_parceria !== false ? produto.taxa_parceria : produto.taxa_pista) || 0);

  // Mesma conta do banco (_calculo_servico): bruto − lavagem = molhado; − secagem = limpo;
  // cliente = bruto − taxa cobrada; organização = limpo − cliente. O percentual da lavagem é o das máquinas (plano com
  // todas; sem máquinas, o do cadastro). tipo: 'pista', 'parceria' ou 'membro' (true/false = parceria/pista).
  BD.contaLavagem = function (produto, valor, tipo, plano) {
    if (tipo === true) tipo = 'parceria';
    if (!tipo) tipo = 'pista';
    const bruto = arred(Number(valor) || 0);
    let taxa = BD.taxaClienteServico(produto, tipo);
    const p = plano === undefined ? BD.planoLavagem(bruto) : plano;
    const taxaLavagem = p && p.taxa != null ? p.taxa : Number(produto.taxa_maquina || 0);
    // Valores finais em reais inteiros (mesma conta do banco, _calculo_servico).
    const lavagem = inteiro(bruto * taxaLavagem / 100);
    const secagem = inteiro((bruto - lavagem) * Number(produto.taxa_secagem || 0) / 100);
    // Membro: desconta o percentual da Gestão, nunca menos que o custo (lavagem + secagem).
    if (tipo === 'membro') taxa = BD.configLavagemAtual().percentualMembro;
    let cliente = inteiro(bruto - bruto * taxa / 100);
    if (tipo === 'membro') {
      cliente = Math.min(bruto - lavagem - secagem, cliente);
      taxa = Math.max(taxa, bruto > 0 ? Math.round((lavagem + secagem) / bruto * 10000) / 100 : 0);
    }
    const minutos = p ? p.duracao : Number(produto.minutos_por_10mil) > 0 ? bruto / 10000 * Number(produto.minutos_por_10mil) : null;
    return { bruto, taxa, lavagem, secagem, cliente, organizacao: inteiro(bruto - lavagem - secagem - cliente), minutos, plano: p };
  };

  // Materiais de uma lavagem: o craft do serviço × as unidades do valor (valor ÷ preço bruto, como na venda).
  BD.materiaisLavagem = (produto, valor, tipo) => {
    if (!produto || !(Number(valor) > 0)) return [];
    const parceria = tipo === true || tipo === 'parceria';
    const preco = Number(parceria && produto.permite_parceria !== false ? produto.preco_com_parceria : produto.preco_sem_parceria) || 1;
    return BD.craftTotal(produto.craft, Math.round(Number(valor) / preco));
  };

  // "12 min 30 s", "1 h 05 min".
  BD.tempoTexto = function (minutos) {
    const s = Math.max(0, Math.ceil(Number(minutos || 0) * 60));
    const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), seg = s % 60;
    if (h) return `${h} h ${String(m).padStart(2, '0')} min`;
    return [m && `${m} min`, seg && `${seg} s`].filter(Boolean).join(' ') || '0 s';
  };

  // "1.500.000", "1.500.000,50" ou "1500000.5" → número.
  function lerValor(texto) {
    let t = String(texto || '').replace(/[^\d.,]/g, '');
    if (t.includes(',')) t = t.replace(/\./g, '').replace(',', '.');
    else if ((t.match(/\./g) || []).length > 1 || /\.\d{3}$/.test(t)) t = t.replace(/\./g, '');
    return Number(t) || 0;
  }
  const valorCampo = (n) => (n ? Number(n).toLocaleString('pt-BR', { maximumFractionDigits: 2 }) : '');

  // ---------------------------------------------------------------- membro do Discord (lavagem para membro)
  // Seletor usado na calculadora (campo Cliente) e no formulário da lavagem. Só vale quem está na lista (servidor do
  // Discord + cadastrados); ao digitar, busca também direto no Discord.
  let membros = [];          // [{ id, nome, usuario, cadastrado }], a mesma lista para todos os seletores
  let carga = null;          // promessa da leitura da lista (nula = ainda não leu ou falhou)
  const semAcento = (t) => String(t || '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase();

  function juntarMembros(lista) {
    const porId = new Map(membros.map((m) => [m.id, m]));
    lista.forEach((m) => { if (m.id) porId.set(m.id, { ...porId.get(m.id), ...m }); });
    membros = [...porId.values()].sort((a, b) => semAcento(a.nome).localeCompare(semAcento(b.nome)));
  }

  function carregarMembros() {
    if (!carga) {
      carga = BD.db.rpc('participantes_opcoes', { p_atualizar: false }).then(({ data, error }) => {
        if (error) { carga = null; throw error; }
        juntarMembros(data.membros || []);
      });
    }
    return carga;
  }

  BD.htmlSeletorMembro = (prefixo) => `<div id="${prefixo}-membro-escolhido" class="participantes-escolhidos"></div>
            <div class="participantes-busca">
              <input id="${prefixo}-membro-busca" type="search" maxlength="60" autocomplete="off" placeholder="Digite para buscar o membro…"
                role="combobox" aria-expanded="false" aria-controls="${prefixo}-membro-opcoes" aria-autocomplete="list">
              <ul id="${prefixo}-membro-opcoes" class="participantes-opcoes" role="listbox" hidden></ul>
            </div>`;

  // raiz: elemento que contém o HTML acima. Devolve { valor(), definir(membro, busca), carregar(), focar(), busca }.
  BD.seletorMembro = function (raiz, prefixo, { aoEscolher, aoErro } = {}) {
    const el = (nome) => raiz.querySelector(`#${prefixo}-membro-${nome}`);
    const busca = el('busca');
    const ul = el('opcoes');
    let escolhido = null; // { id, nome }
    let visiveis = [];
    let timer = null;
    let seq = 0;

    function filtrar() {
      const q = semAcento(busca.value.trim());
      const aberto = !!q && document.activeElement === busca;
      visiveis = aberto ? membros.filter((m) => semAcento(m.nome).includes(q) || semAcento(m.usuario).includes(q)).slice(0, 30) : [];
      ul.innerHTML = visiveis.map((m, i) => `<li role="option" data-membro="${i}" aria-selected="${i === 0}">${esc(m.nome)}${m.usuario && semAcento(m.usuario) !== semAcento(m.nome) ? `<small>@${esc(m.usuario)}</small>` : ''}</li>`).join('')
        + (aberto && !visiveis.length ? '<li aria-disabled="true">Nenhum membro com esse nome no Discord</li>' : '');
      ul.hidden = !aberto;
      busca.setAttribute('aria-expanded', String(aberto));
    }

    function definir(membro, texto) {
      seq++; // descarta busca em andamento
      clearTimeout(timer);
      escolhido = membro && membro.id ? { id: membro.id, nome: membro.nome } : null;
      busca.value = escolhido ? '' : texto || '';
      busca.classList.remove('invalido');
      el('escolhido').innerHTML = escolhido
        ? `<span class="participante-chip" title="Membro do Discord">🐉 ${esc(escolhido.nome)}<button type="button" data-tirar-membro aria-label="Trocar o membro">✕</button></span>` : '';
      filtrar();
      busca.closest('.participantes-busca').hidden = !!escolhido;
    }

    function escolher(i) {
      const m = visiveis[i];
      if (!m) return;
      definir(m);
      if (aoEscolher) aoEscolher(escolhido);
    }

    const carregar = () => carregarMembros().then(filtrar, (e) => { if (aoErro) aoErro(BD.mensagemErro(e)); });

    busca.addEventListener('input', () => {
      filtrar();
      clearTimeout(timer);
      const n = ++seq;
      const q = busca.value.trim();
      if (q.length < 2) return;
      timer = setTimeout(async () => {
        const { data } = await BD.db.rpc('buscar_membros_discord', { p_texto: q });
        if (n !== seq || !Array.isArray(data) || !data.length) return;
        juntarMembros(data);
        filtrar();
      }, 350);
    });
    busca.addEventListener('focus', filtrar);
    busca.addEventListener('blur', () => setTimeout(filtrar, 150));
    busca.addEventListener('keydown', (e) => {
      const itens = [...ul.querySelectorAll('[data-membro]')];
      const atual = itens.findIndex((li) => li.getAttribute('aria-selected') === 'true');
      if (e.key === 'Enter') {
        e.preventDefault(); // não envia o formulário
        if (atual >= 0) escolher(atual);
      } else if ((e.key === 'ArrowDown' || e.key === 'ArrowUp') && itens.length) {
        e.preventDefault();
        const prox = (atual + (e.key === 'ArrowDown' ? 1 : -1) + itens.length) % itens.length;
        itens.forEach((li, i) => li.setAttribute('aria-selected', String(i === prox)));
        itens[prox].scrollIntoView({ block: 'nearest' });
      } else if (e.key === 'Escape' && busca.value) {
        e.stopPropagation(); // limpa a busca sem fechar o formulário
        busca.value = '';
        filtrar();
      }
    });
    ul.addEventListener('mousedown', (e) => {
      e.preventDefault(); // mantém o foco no campo
      const li = e.target.closest('[data-membro]');
      if (li) escolher(Number(li.dataset.membro));
    });
    el('escolhido').addEventListener('click', (e) => {
      if (!e.target.closest('[data-tirar-membro]')) return;
      definir(null);
      busca.focus();
    });
    return { valor: () => escolhido, definir, carregar, focar: () => busca.focus(), busca };
  };

  let modal = null;
  let opcoes = null;
  let seletor = null; // membro do Discord no formulário

  function criarModal() {
    modal = document.createElement('div');
    modal.id = 'modal-lavagem';
    modal.className = 'modal-fundo';
    modal.hidden = true;
    modal.innerHTML = `
      <form class="modal modal-largo cartao" role="dialog" aria-modal="true" aria-labelledby="lavagem-titulo" novalidate>
        <h2 id="lavagem-titulo">🫧 Agendar lavagem</h2>
        <p id="lavagem-venda" class="dica" hidden></p>
        <div id="lavagem-servico-bloco">
          <label class="rotulo" for="lavagem-servico">Serviço <span class="obrigatorio">*</span></label>
          <select id="lavagem-servico"></select>
        </div>
        <div class="grade-form">
          <div id="lavagem-membro-bloco" hidden><label class="rotulo" for="lavagem-membro-busca">Membro do Discord <span class="obrigatorio">*</span></label>
            ${BD.htmlSeletorMembro('lavagem')}</div>
          <div id="lavagem-nome-bloco"><label class="rotulo" for="lavagem-nome">Nome <span class="obrigatorio">*</span></label>
            <input id="lavagem-nome" type="text" maxlength="60" autocomplete="off" placeholder="Nome do cliente"></div>
          <div><label class="rotulo" for="lavagem-id">ID <span class="obrigatorio">*</span></label>
            <input id="lavagem-id" type="text" maxlength="30" autocomplete="off" placeholder="Passaporte (ex.: 10234)"></div>
          <div><label class="rotulo" for="lavagem-contato">Contato <span class="opcional">(opcional)</span></label>
            <input id="lavagem-contato" type="text" maxlength="60" autocomplete="off" placeholder="Telefone ou Discord"></div>
          <div><label class="rotulo" for="lavagem-valor">Valor a lavar <span class="obrigatorio">*</span></label>
            <input id="lavagem-valor" type="text" inputmode="decimal" maxlength="22" autocomplete="off" placeholder="Ex.: 1.000.000"></div>
        </div>
        <p id="lavagem-tipo-fixo" class="lavagem-tipo-fixo" hidden></p>
        <div id="lavagem-tipo-bloco">
        <span class="rotulo">Tipo <span class="obrigatorio">*</span></span>
        <div class="seletor-parceria" role="radiogroup" aria-label="Pista, parceria ou membro">
          <label><input type="radio" name="lavagem-tipo" value="sem" checked><span>Pista</span></label>
          <label><input type="radio" name="lavagem-tipo" value="com"><span>Parceria</span></label>
          <label><input type="radio" name="lavagem-tipo" value="membro"><span>Membro</span></label>
        </div>
        <div id="lavagem-parceria-bloco" hidden>
          <label class="rotulo" for="lavagem-parceria">Parceria <span class="opcional">(opcional)</span></label>
          <select id="lavagem-parceria"></select>
        </div>
        </div>
        <label class="opcao-pago"><input id="lavagem-pago" type="checkbox"><span><span class="opcao-pago-marca" aria-hidden="true"></span>💵 Pagar o cliente antecipado</span></label>
        <label class="rotulo" for="lavagem-observacao">Observação <span class="opcional">(opcional)</span></label>
        <textarea id="lavagem-observacao" maxlength="300" rows="2" placeholder="Ex.: horário combinado, local de entrega…"></textarea>
        <ul id="lavagem-previa" class="resumo-lista lavagem-previa"></ul>
        <p id="lavagem-erro" class="status erro" hidden></p>
        <button id="lavagem-salvar" type="submit" class="botao-primario botao-bloco">🫧 Adicionar à fila</button>
        <button type="button" class="botao-secundario botao-bloco" data-fechar-lavagem>Cancelar</button>
      </form>`;
    document.body.appendChild(modal);
    const $ = (id) => modal.querySelector('#' + id);
    modal.addEventListener('click', (e) => {
      if (e.target === modal || e.target.closest('[data-fechar-lavagem]')) BD.fecharModal(modal);
    });
    document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !modal.hidden) BD.fecharModal(modal); });
    modal.querySelectorAll('input[name="lavagem-tipo"]').forEach((r) => r.addEventListener('change', () => {
      $('lavagem-parceria-bloco').hidden = !comParceria() || !opcoes.parcerias.length;
      ajustarMembro();
      atualizarPrevia();
    }));
    ['lavagem-servico', 'lavagem-valor'].forEach((id) => $(id).addEventListener('input', atualizarPrevia));
    $('lavagem-pago').addEventListener('change', atualizarPrevia);
    // Copiar o valor a pagar ao cliente (pagamento antecipado).
    $('lavagem-previa').addEventListener('click', (e) => {
      const b = e.target.closest('[data-copiar-previa]');
      if (!b) return;
      BD.copiar(b.dataset.copiarPrevia).then(() => { b.textContent = '✅ Copiado'; }, () => BD.toast('Não foi possível copiar.', 'erro'));
    });
    $('lavagem-valor').addEventListener('blur', () => {
      const n = lerValor($('lavagem-valor').value);
      if (n) $('lavagem-valor').value = valorCampo(n);
    });
    // Escolher uma parceria preenche o nome, se estiver vazio.
    $('lavagem-parceria').addEventListener('change', () => {
      const p = $('lavagem-parceria').selectedOptions[0];
      if ($('lavagem-parceria').value && !$('lavagem-nome').value.trim()) $('lavagem-nome').value = p.textContent;
    });
    modal.querySelector('form').addEventListener('submit', salvar);
    seletor = BD.seletorMembro(modal, 'lavagem', { aoEscolher: () => campo('lavagem-id').focus(), aoErro: mostrarErro });
  }

  // Mostra o seletor de membro no lugar do nome quando o tipo é Membro.
  function ajustarMembro() {
    const m = ehMembro();
    campo('lavagem-membro-bloco').hidden = !m;
    campo('lavagem-nome-bloco').hidden = m;
    if (m) seletor.carregar();
  }

  const campo = (id) => modal.querySelector('#' + id);
  const comParceria = () => modal.querySelector('input[name="lavagem-tipo"]:checked').value === 'com';
  const ehMembro = () => modal.querySelector('input[name="lavagem-tipo"]:checked').value === 'membro';
  const tipoAtual = () => (comParceria() ? 'parceria' : ehMembro() ? 'membro' : 'pista');
  const servicoAtual = () => opcoes.servicos.find((s) => s.id === campo('lavagem-servico').value);

  function atualizarPrevia() {
    const s = servicoAtual();
    const valor = lerValor(campo('lavagem-valor').value);
    const lista = campo('lavagem-previa');
    if (!s || !valor) { lista.innerHTML = ''; return; }
    // Editando uma lavagem em andamento: a conta é a das máquinas que ela ocupa.
    const l = opcoes.lavagem;
    const ocupadas = l && l.maquinas_ids && l.maquinas_ids.length ? BD.configLavagemAtual().lista.filter((m) => l.maquinas_ids.includes(m.id)) : null;
    const c = BD.contaLavagem(s, valor, tipoAtual(), ocupadas && ocupadas.length ? BD.planoLavagem(valor, ocupadas) : undefined);
    const pago = campo('lavagem-pago').checked;
    lista.innerHTML = `
      <li><span>💸 Custo</span><span>− ${formatarValor(c.lavagem + c.secagem)}</span></li>
      ${pago ? `<li class="lavagem-previa-cliente lavagem-previa-pagar"><span>💵 Pagar ao cliente agora (taxa ${BD.esc(String(c.taxa).replace('.', ','))}%)</span><strong>${formatarValor(c.cliente)}</strong>
        <button type="button" class="botao botao-pequeno" data-copiar-previa="${Math.round(c.cliente)}">📋 Copiar</button></li>
      <li><span>🏦 Depositar no painel ao concluir (organização + cliente)</span><strong>${formatarValor(c.organizacao + c.cliente)}</strong></li>`
    : `${c.organizacao > 0 ? `<li><span>🏦 Depositar no painel (organização)</span><strong>${formatarValor(c.organizacao)}</strong></li>` : '<li><span>🏦 Painel</span><span>nada a depositar (membro)</span></li>'}
      <li class="lavagem-previa-cliente"><span>💵 Devolver ao cliente (taxa ${BD.esc(String(c.taxa).replace('.', ','))}%)</span><strong>${formatarValor(c.cliente)}</strong></li>`}
      ${BD.materiaisLavagem(s, valor, tipoAtual()).map((m) => `<li><span>🧰 ${BD.esc(m.material)}</span><span>${m.quantidade.toLocaleString('pt-BR')} und.</span></li>`).join('')}
      ${c.minutos != null ? `<li><span>⏱ Tempo da lavagem</span><span>${tempoComMaquinas(c.minutos, valor, c.plano)}</span></li>` : ''}`;
  }

  // Tempo com as máquinas (plano com todas, como se estivessem livres): mostra os lotes e as máquinas usadas.
  function tempoComMaquinas(minutos, valor, plano) {
    const p = plano === undefined ? BD.planoLavagem(valor) : plano;
    if (!p) return BD.tempoTexto(minutos);
    const maq = p.maquinas.length;
    return BD.tempoTexto(p.duracao)
      + (p.lotes > 1 || maq > 1 ? ` · ${p.lotes} lote${p.lotes > 1 ? 's' : ''} em ${maq} máquina${maq > 1 ? 's' : ''}` : '');
  }
  BD.tempoComMaquinas = tempoComMaquinas;

  function mostrarErro(texto) {
    campo('lavagem-erro').textContent = texto || '';
    campo('lavagem-erro').hidden = !texto;
  }

  // opcoes: { servicos, parcerias, lavagem (para editar), inicial: { produto_id, valor, com_parceria, parceria_id, nome, venda_id, venda_numero }, aoSalvar }
  BD.formLavagem = function (o) {
    if (!modal) criarModal();
    BD.configLavagem().then(() => { if (!modal.hidden) atualizarPrevia(); });
    opcoes = { parcerias: [], ...o };
    const l = o.lavagem || null;
    const ini = l || o.inicial || {};
    const servicos = opcoes.servicos.filter((s) => s.ativo !== false || (l && s.id === l.produto_id));
    if (!servicos.length) return BD.toast('Nenhum serviço de lavagem cadastrado (categoria Serviços, no painel).', 'erro');
    campo('lavagem-titulo').textContent = l ? `✏️ Editar lavagem #${l.numero}` : '🫧 Agendar lavagem';
    campo('lavagem-salvar').textContent = l ? '💾 Salvar' : '🫧 Adicionar à fila';
    campo('lavagem-servico').innerHTML = servicos.map((s) => `<option value="${esc(s.id)}">${esc(s.nome)}</option>`).join('');
    campo('lavagem-servico').value = servicos.some((s) => s.id === ini.produto_id) ? ini.produto_id : servicos[0].id;
    campo('lavagem-servico-bloco').hidden = servicos.length < 2;
    campo('lavagem-parceria').innerHTML = '<option value="">—</option>'
      + opcoes.parcerias.map((p) => `<option value="${esc(p.id)}">${esc(p.nome)}</option>`).join('');
    campo('lavagem-parceria').value = opcoes.parcerias.some((p) => p.id === ini.parceria_id) ? ini.parceria_id : '';
    modal.querySelector(`input[name="lavagem-tipo"][value="${ini.com_parceria ? 'com' : ini.membro ? 'membro' : 'sem'}"]`).checked = true;
    campo('lavagem-parceria-bloco').hidden = !ini.com_parceria || !opcoes.parcerias.length;
    // Vindo da calculadora: pista ou parceria (e o parceiro) já foram escolhidos lá e não mudam aqui.
    const travado = !!o.travarTipo;
    campo('lavagem-tipo-bloco').hidden = travado;
    campo('lavagem-tipo-fixo').hidden = !travado;
    const parceiroNome = ini.com_parceria && campo('lavagem-parceria').value ? campo('lavagem-parceria').selectedOptions[0].textContent : '';
    campo('lavagem-tipo-fixo').innerHTML = ini.com_parceria
      ? `🤝 <strong>Parceria</strong>${parceiroNome ? ` — ${esc(parceiroNome)}` : ''} <span class="dica">(da calculadora)</span>`
      : ini.membro ? '🐉 <strong>Membro</strong> <span class="dica">(da calculadora; sem comissão)</span>'
        : '🛣️ <strong>Pista</strong> <span class="dica">(da calculadora)</span>';
    campo('lavagem-nome').value = ini.nome || '';
    // Membro: o já escolhido (ao editar ou na calculadora); sem ele, o nome vira a busca.
    seletor.definir(ini.membro && ini.membro_discord_id ? { id: ini.membro_discord_id, nome: ini.nome } : null, ini.membro ? ini.nome : '');
    ajustarMembro();
    campo('lavagem-id').value = ini.id_cliente || '';
    campo('lavagem-contato').value = ini.contato || '';
    campo('lavagem-valor').value = valorCampo(ini.valor);
    campo('lavagem-observacao').value = ini.observacao || '';
    campo('lavagem-pago').checked = !!ini.pago_antecipado;
    // Depois da venda registrada, o pagamento antecipado não muda mais.
    campo('lavagem-pago').disabled = !!(l && l.venda_id);
    campo('lavagem-venda').hidden = !ini.venda_numero;
    campo('lavagem-venda').textContent = ini.venda_numero ? `🧾 Ligada à venda #${ini.venda_numero}` : '';
    campo('lavagem-salvar').disabled = false;
    mostrarErro('');
    atualizarPrevia();
    const primeiro = ini.membro && !seletor.valor() ? campo('lavagem-membro-busca')
      : [ini.membro ? null : 'lavagem-nome', 'lavagem-id', 'lavagem-valor'].filter(Boolean).map(campo).find((c) => !c.value.trim());
    BD.abrirModal(modal, primeiro || campo('lavagem-id'));
  };

  async function salvar(e) {
    e.preventDefault();
    const l = opcoes.lavagem || null;
    const ini = l || opcoes.inicial || {};
    const membro = ehMembro() ? seletor.valor() : null;
    const dados = {
      nome: ehMembro() ? (membro ? membro.nome : '') : campo('lavagem-nome').value.trim(),
      id_cliente: campo('lavagem-id').value.trim(),
      contato: campo('lavagem-contato').value.trim(),
      valor: lerValor(campo('lavagem-valor').value),
    };
    const faltando = [ehMembro() ? ['lavagem-membro-busca', !membro, 'o membro do Discord (selecione na lista)'] : ['lavagem-nome', dados.nome.length < 2, 'o nome'], ['lavagem-id', !dados.id_cliente, 'o ID'], ['lavagem-valor', !(dados.valor > 0), 'o valor a lavar']].filter((x) => x[1]);
    modal.querySelectorAll('.invalido').forEach((c) => c.classList.remove('invalido'));
    if (faltando.length) {
      faltando.forEach(([id]) => campo(id).classList.add('invalido'));
      campo(faltando[0][0]).focus();
      return mostrarErro(`Informe ${faltando.map((x) => x[2]).join(', ')}.`);
    }
    const botao = campo('lavagem-salvar');
    botao.disabled = true;
    const com = comParceria();
    const { data, error } = await BD.db.rpc('salvar_lavagem', {
      p_id: l ? l.id : null,
      p_produto_id: campo('lavagem-servico').value,
      p_nome: dados.nome,
      p_contato: dados.contato || null,
      p_id_cliente: dados.id_cliente,
      p_valor: dados.valor,
      p_com_parceria: com,
      p_parceria_id: com ? (campo('lavagem-parceria').value || null) : null,
      p_observacao: campo('lavagem-observacao').value.trim() || null,
      p_venda_id: l ? null : (ini.venda_id || null),
      p_membro: ehMembro(),
      p_membro_discord_id: membro ? membro.id : null,
      p_pago_antecipado: campo('lavagem-pago').disabled ? null : campo('lavagem-pago').checked,
    });
    botao.disabled = false;
    if (error) return mostrarErro(BD.mensagemErro(error));
    BD.fecharModal(modal);
    if (!l) {
      const frente = Number(data.na_frente || 0);
      BD.toast(`Lavagem #${data.numero} na fila${frente ? ` (${frente} na frente)` : ' (é a próxima)'}${campo('lavagem-pago').checked ? ' · cliente marcado como PAGO' : ''}.`, 'ok');
    } else {
      BD.toast(`Lavagem #${data.numero} atualizada.`, 'ok');
    }
    if (opcoes.aoSalvar) opcoes.aoSalvar(data);
  }
})();
