# A próxima do set apareceu entre as sugestões?

De cada set escrito à mão, mostre só o começo à Montagem. Depois de ouvir a primeira faixa, por exemplo, esconda todas as escolhas seguintes. A regra sugere músicas da biblioteca inteira, inclusive as que nunca entraram nesse set. Revele a faixa que o DJ escolheu, dê o crédito e só então acrescente essa faixa ao set. A sugestão do programa nunca vira resposta por ter sido sugerida.

O teste usa 30 gravações sintéticas e 12 ordens de sete faixas. São 72 escolhas por regra. Há quatro sets por grupo, com ênfase em pulso, tom ou contraste. Todas as faixas ficam disponíveis desde o começo, sem filtro de estilo. Os números representam esta bancada. Ainda falta medir sets preparados por uma pessoa em uma biblioteca maior.

- **Entre as três** mede a fração de escolhas em que a próxima gravação estava nas três primeiras sugestões.
- **MRR até 12** dá 1 à primeira, 1/2 à segunda, 1/3 à terceira e assim por diante. Depois da posição 12 o crédito é zero.
- Empates dividem o crédito de todas as posições que ocupam. A comparação pede a lista inteira para enxergar empates que cruzam a posição 12. Uma cópia com o mesmo identificador de conteúdo vale. Sem esse dado é preciso o mesmo registro. O título sozinho nunca basta.
- Cada set pesa o mesmo. Para trocar, exija pelo menos 10 pontos percentuais a mais entre as três, ganho de 0,05 no MRR, vitória entre as três em pelo menos dois terços dos sets e perda máxima de 5 pontos em qualquer grupo.

O controle usa os pesos reais de `Sets.next_candidates`. A alternativa de pulso troca os pesos da harmonia e do andamento, de 30 e 8 para 8 e 30. A de avaliação reduz a harmonia a 15 e aumenta a nota de 2 para 17. As demais parcelas ficam iguais.

O Actions executa `test/beatgrid/next_choice_test.exs` em um banco descartável. O passo de comparação usa `test/rigs/compare.mjs` para cobrar os mesmos 72 históricos, listas disponíveis e respostas nas três versões. Procure `CHOICE` no resultado do teste para ver os acertos. Os arquivos de comparação contêm só os números do catálogo sintético.
