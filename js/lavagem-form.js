// Fila de lavagem: conta do serviço e o formulário de agendar/editar (usado na calculadora e na página Fabricação).
(function () {
  const { esc, formatarValor } = BD;
  const arred = (v) => Math.round(v * 100) / 100;
  const inteiro = (v) => Math.round(Math.round(v * 1e6) / 1e6); // reais inteiros, sem centavos

  // Mesma conta do banco (_calculo_servico): bruto − lavagem = molhado; − secagem = limpo;
  // cliente = bruto − taxa cobrada; organização = limpo − cliente.
  BD.contaLavagem = function (produto, valor, comParceria) {
    const bruto = arred(Number(valor) || 0);
    const taxa = Number((comParceria && produto.permite_parceria !== false ? produto.taxa_parceria : produto.taxa_pista) || 0);
    // Valores finais em reais inteiros (mesma conta do banco, _calculo_servico).
    const lavagem = inteiro(bruto * Number(produto.taxa_maquina || 0) / 100);
    const secagem = inteiro((bruto - lavagem) * Number(produto.taxa_secagem || 0) / 100);
    const cliente = inteiro(bruto - bruto * taxa / 100);
    const minutos = Number(produto.minutos_por_10mil) > 0 ? bruto / 10000 * Number(produto.minutos_por_10mil) : null;
    return { bruto, taxa, lavagem, secagem, cliente, organizacao: inteiro(bruto - lavagem - secagem - cliente), minutos };
  };

  // Máquinas de lavagem (gestão): { maquinas, maximo } — maximo nulo = sem limite por máquina. Lido uma vez.
  let configLavagem = null;
  BD.configLavagem = async function () {
    if (!configLavagem) {
      const { data } = await BD.db.rpc('lavagem_config');
      configLavagem = { maquinas: Math.max(1, Number(data && data.maquinas) || 1), maximo: data && Number(data.maximo) > 0 ? Number(data.maximo) : null };
    }
    return configLavagem;
  };
  BD.configLavagemAtual = () => configLavagem || { maquinas: 1, maximo: null };
  // Lotes: valor ÷ máximo por máquina (mesma conta do banco, _lavagem_lotes).
  BD.lotesLavagem = (valor, cfg = BD.configLavagemAtual()) => (cfg.maximo ? Math.max(1, Math.ceil(Number(valor || 0) / cfg.maximo)) : 1);
  // Duração: o tempo total em lotes iguais, rodando em `maquinas` ao mesmo tempo (_lavagem_duracao).
  BD.duracaoLavagem = function (minutos, lotes, maquinas) {
    const l = Math.max(1, Number(lotes) || 1);
    const m = Math.max(1, Math.min(Number(maquinas) || 1, l));
    return (Number(minutos) || 0) / l * Math.ceil(l / m);
  };

  // Materiais de uma lavagem: o craft do serviço × as unidades do valor (valor ÷ preço bruto, como na venda).
  BD.materiaisLavagem = (produto, valor, comParceria) => {
    if (!produto || !(Number(valor) > 0)) return [];
    const preco = Number(comParceria && produto.permite_parceria !== false ? produto.preco_com_parceria : produto.preco_sem_parceria) || 1;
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

  let modal = null;
  let opcoes = null;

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
          <div><label class="rotulo" for="lavagem-nome">Nome <span class="obrigatorio">*</span></label>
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
        <span class="rotulo">Parceiro? <span class="obrigatorio">*</span></span>
        <div class="seletor-parceria" role="radiogroup" aria-label="Cliente parceiro ou não">
          <label><input type="radio" name="lavagem-tipo" value="sem" checked><span>Não (pista)</span></label>
          <label><input type="radio" name="lavagem-tipo" value="com"><span>Sim (parceria)</span></label>
        </div>
        <div id="lavagem-parceria-bloco" hidden>
          <label class="rotulo" for="lavagem-parceria">Parceria <span class="opcional">(opcional)</span></label>
          <select id="lavagem-parceria"></select>
        </div>
        </div>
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
      atualizarPrevia();
    }));
    ['lavagem-servico', 'lavagem-valor'].forEach((id) => $(id).addEventListener('input', atualizarPrevia));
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
  }

  const campo = (id) => modal.querySelector('#' + id);
  const comParceria = () => modal.querySelector('input[name="lavagem-tipo"]:checked').value === 'com';
  const servicoAtual = () => opcoes.servicos.find((s) => s.id === campo('lavagem-servico').value);

  function atualizarPrevia() {
    const s = servicoAtual();
    const valor = lerValor(campo('lavagem-valor').value);
    const lista = campo('lavagem-previa');
    if (!s || !valor) { lista.innerHTML = ''; return; }
    const c = BD.contaLavagem(s, valor, comParceria());
    lista.innerHTML = `
      <li><span>Lavagem (${BD.esc(String(Number(s.taxa_maquina || 0)).replace('.', ','))}%)</span><span>− ${formatarValor(c.lavagem)}</span></li>
      ${c.secagem ? `<li><span>Secagem (${BD.esc(String(Number(s.taxa_secagem || 0)).replace('.', ','))}% do molhado)</span><span>− ${formatarValor(c.secagem)}</span></li>` : ''}
      <li><span>🏦 Depositar no painel (organização)</span><strong>${formatarValor(c.organizacao)}</strong></li>
      <li class="lavagem-previa-cliente"><span>💵 Devolver ao cliente (taxa ${BD.esc(String(c.taxa).replace('.', ','))}%)</span><strong>${formatarValor(c.cliente)}</strong></li>
      ${BD.materiaisLavagem(s, valor, comParceria()).map((m) => `<li><span>🧰 ${BD.esc(m.material)}</span><span>${m.quantidade.toLocaleString('pt-BR')} und.</span></li>`).join('')}
      ${c.minutos != null ? `<li><span>⏱ Tempo da lavagem</span><span>${tempoComMaquinas(c.minutos, valor)}</span></li>` : ''}`;
  }

  // Tempo com as máquinas: uma por lote, até o total; mostra os lotes quando passa do máximo de uma máquina.
  function tempoComMaquinas(minutos, valor) {
    const cfg = BD.configLavagemAtual();
    const lotes = BD.lotesLavagem(valor, cfg);
    const maq = Math.min(lotes, cfg.maquinas);
    return BD.tempoTexto(BD.duracaoLavagem(minutos, lotes, maq))
      + (lotes > 1 ? ` · ${lotes} lotes de até ${formatarValor(cfg.maximo)} em ${maq} máquina${maq > 1 ? 's' : ''}` : '');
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
    modal.querySelector(`input[name="lavagem-tipo"][value="${ini.com_parceria ? 'com' : 'sem'}"]`).checked = true;
    campo('lavagem-parceria-bloco').hidden = !ini.com_parceria || !opcoes.parcerias.length;
    // Vindo da calculadora: pista ou parceria (e o parceiro) já foram escolhidos lá e não mudam aqui.
    const travado = !!o.travarTipo;
    campo('lavagem-tipo-bloco').hidden = travado;
    campo('lavagem-tipo-fixo').hidden = !travado;
    const parceiroNome = ini.com_parceria && campo('lavagem-parceria').value ? campo('lavagem-parceria').selectedOptions[0].textContent : '';
    campo('lavagem-tipo-fixo').innerHTML = ini.com_parceria
      ? `🤝 <strong>Parceria</strong>${parceiroNome ? ` — ${esc(parceiroNome)}` : ''} <span class="dica">(da calculadora)</span>`
      : '🛣️ <strong>Pista</strong> <span class="dica">(da calculadora)</span>';
    campo('lavagem-nome').value = ini.nome || '';
    campo('lavagem-id').value = ini.id_cliente || '';
    campo('lavagem-contato').value = ini.contato || '';
    campo('lavagem-valor').value = valorCampo(ini.valor);
    campo('lavagem-observacao').value = ini.observacao || '';
    campo('lavagem-venda').hidden = !ini.venda_numero;
    campo('lavagem-venda').textContent = ini.venda_numero ? `🧾 Ligada à venda #${ini.venda_numero}` : '';
    campo('lavagem-salvar').disabled = false;
    mostrarErro('');
    atualizarPrevia();
    const primeiro = ['lavagem-nome', 'lavagem-id', 'lavagem-valor'].map(campo).find((c) => !c.value.trim());
    BD.abrirModal(modal, primeiro || campo('lavagem-nome'));
  };

  async function salvar(e) {
    e.preventDefault();
    const l = opcoes.lavagem || null;
    const ini = l || opcoes.inicial || {};
    const dados = {
      nome: campo('lavagem-nome').value.trim(),
      id_cliente: campo('lavagem-id').value.trim(),
      contato: campo('lavagem-contato').value.trim(),
      valor: lerValor(campo('lavagem-valor').value),
    };
    const faltando = [['lavagem-nome', dados.nome.length < 2, 'o nome'], ['lavagem-id', !dados.id_cliente, 'o ID'], ['lavagem-valor', !(dados.valor > 0), 'o valor a lavar']].filter((x) => x[1]);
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
    });
    botao.disabled = false;
    if (error) return mostrarErro(BD.mensagemErro(error));
    BD.fecharModal(modal);
    if (!l) {
      const frente = Number(data.na_frente || 0);
      BD.toast(`Lavagem #${data.numero} na fila${frente ? ` (${frente} na frente)` : ' (é a próxima)'}.`, 'ok');
    } else {
      BD.toast(`Lavagem #${data.numero} atualizada.`, 'ok');
    }
    if (opcoes.aoSalvar) opcoes.aoSalvar(data);
  }
})();
