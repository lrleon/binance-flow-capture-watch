# Vigía de la captura

Mira cada hora si
[binance-flow-capture-anchors](https://github.com/lrleon/binance-flow-capture-anchors)
recibió una línea en las últimas 7 horas. Si no, abre un issue; cuando vuelve a
recibir, lo cierra.

- `watch.rb`: la comprobación.
- `.github/workflows/watch.yml`: cuándo corre. Cada corrida deja pedida la siguiente, después de
  la espera de 55 minutos del environment `hourly`.

El código se mantiene en otro repositorio y se copia aquí.
