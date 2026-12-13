# Cursor Overlay dla Sublime Text (macOS)

Nakładka, która przyciąga wzrok do kursora tekstowego podczas udostępniania ekranu.
Każdy skok kursora rysuje łuk od poprzedniego miejsca do nowego, ponad wierszem przy skokach
w poziomie i z boku przy skokach w pionie.

Style mają nazwy. Wbudowane są w kluczu `styles`, własne dopisujesz w `user_styles`
w ustawieniach użytkownika, a klucz `style` wybiera styl po nazwie. Każdy wpis ma wszystkie
parametry: rodzaj (`line` albo `rainbow`), kolor, grubość, krycie, czasy lotu i znikania,
sposób znikania, kształt łuku, efekt lądowania (`landing`) i dźwięk (`sound`).
Wbudowane:

- **Line**: biegnie łukiem, potem cienieje i skraca się od tyłu; lądowanie: kręgi;
  dźwięk: kreskówkowy gwizdek i „boing”.
- **Arc**: cienki, wyższy łuk, który skraca się od tyłu i gaśnie; lądowanie: błysk;
  dźwięk: brzęczące machnięcie energetycznym mieczem.
- **Rainbow**: sześć pasm stałej szerokości; lądowanie: pikselowa chmurka;
  dźwięk: dzwoneczki w locie i pyknięcie.

Dźwięki są syntetyzowane w helperze. Efekt lądowania i dźwięk wyłączasz wartością `"none"`.
Styl wybierasz z palety komend: **Cursor Overlay: Choose Style** (wszystkie style,
wbudowane i własne, z podglądem na żywo).

## Jak to działa

- `CursorOverlay.py` (wtyczka, Python 3.14) liczy środki kursorów we współrzędnych okna
  przez `View.text_to_window` i wysyła je jako JSON, jedna wiadomość na linię, na stdin helpera.
- `helper/main.swift` znajduje okno Sublime przez `CGWindowListCopyWindowInfo`, ustawia nad nim
  przezroczyste okno (`NSPanel`, `ignoresMouseEvents`) i rysuje animację przez Core Animation.
  Gdy Sublime się zamknie, stdin helpera dostaje EOF i helper kończy pracę.

## Instalacja

1. Zbuduj helper (wymaga Xcode Command Line Tools):

   ```sh
   ./helper/build.sh
   ```

2. Podlinkuj repozytorium jako pakiet o nazwie `CursorOverlay`:

   ```sh
   ln -s "$(pwd)" ~/Library/Application\ Support/Sublime\ Text/Packages/CursorOverlay
   ```

3. W Sublime: paleta komend, **Cursor Overlay: Toggle**. W pasku statusu pojawi się „● Nakładka”.

Udostępniaj **cały ekran**, nie samo okno Sublime: nakładka jest osobnym oknem.

## Kalibracja (spike A)

1. Włącz `"crosshair": true` w **Preferences: Cursor Overlay Settings**.
2. Włącz nakładkę i postaw kursor w tekście. Przerywany krzyżyk powinien przecinać się na kursorze.
3. Domyślnie `title_offset` to `"auto"` (helper mierzy je sam z kliknięć myszą w tekst; do tego czasu pasek tytułu z AppKit, 0 na pełnym ekranie). Jeśli krzyżyk jest przesunięty w pionie, ustaw liczbę (w punktach, może być ujemna).
4. **Cursor Overlay: Debug Coordinates** wypisuje do konsoli Sublime współrzędne z API
   oraz listę okien Sublime z Quartz (bounds, PID, czy tytuł jest dostępny bez Nagrywania ekranu).

## Do sprawdzenia (spike B)

- Czy kliknięcia przechodzą przez nakładkę.
- Czy nakładka jest nad Sublime w trybie pełnoekranowym.
- Czy widać ją w Zoom, Meet i Teams przy udostępnianiu całego ekranu.
