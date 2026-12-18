# Chase the Caret dla Sublime Text (macOS)

[English version](README.md)

Podczas udostępniania ekranu widzowie łatwo gubią kursor tekstowy. Chase the Caret animuje
każdy skok kursora w Sublime Text: krótki łuk leci od starego miejsca do nowego, ląduje
z małym efektem i, jeśli chcesz, z dźwiękiem. Pisanie i przejście o jedną linię strzałką
nie są animowane.

![Styl Rainbow: mała tęcza leci do nowego miejsca kursora i ląduje w pikselowej chmurce](docs/gifs/rainbow.gif)

## Wymagania

- macOS (sprawdzone na macOS 26 z Sublime Text build 4215).
- Sublime Text 4 z hostem wtyczek Python 3.14.
- Xcode Command Line Tools do zbudowania helpera (`xcode-select --install`).

## Instalacja

1. Sklonuj repozytorium i zbuduj helper:

   ```sh
   ./helper/build.sh
   ```

2. Podlinkuj repozytorium do folderu `Packages` Sublime jako pakiet o nazwie `ChaseTheCaret`:

   ```sh
   ln -s "$(pwd)" ~/Library/Application\ Support/Sublime\ Text/Packages/ChaseTheCaret
   ```

3. W Sublime uruchom z palety komend **Chase the Caret: Choose Style** i wybierz styl.
   Nakładka się włącza i odtąd startuje razem z Sublime. Gdy działa, w pasku statusu
   widać „Caret trail: <nazwa stylu>”.

Udostępniaj **cały ekran**, nie samo okno Sublime: nakładka jest osobnym oknem.

## Komendy

| Komenda | Co robi |
|---|---|
| Chase the Caret: Rebuild and Restart | Zatrzymuje helper, przebudowuje go przez `helper/build.sh` i włącza nakładkę z powrotem. Wynik budowania trafia do konsoli. |
| Chase the Caret: Choose Style | Pokazuje wszystkie style, wbudowane i własne, oraz **Off**. Po wyborze stylu drugie menu pyta o wariant: **Full style** (pełny), **No sound** (bez dźwięku), **No target** (bez celu) albo **No sound, no target** (bez obu); tylko te, które w danym stylu coś zmieniają. Wybór włącza nakładkę. Enter wybiera i zapisuje, Esc niczego nie zmienia. |
| Chase the Caret: Off | Wyłącza nakładkę (wybiera **Off**). |
| Chase the Caret: Toggle Target | Pokazuje albo ukrywa cel (figurkę w miejscu lądowania) we wszystkich stylach, bez tworzenia nowego stylu. |
| Chase the Caret: Debug Coordinates | Wypisuje do konsoli dane o współrzędnych, do diagnozowania problemów. |
| Preferences: Chase the Caret Settings | Otwiera obok siebie ustawienia domyślne i użytkownika. |

## Style

Styl ma nazwę. Ustawienie `style` wybiera go po nazwie. Wbudowane style są zdefiniowane
w `styles`; własne dopisujesz w `user_styles` w ustawieniach użytkownika. Wszystkie widać
w **Choose Style**. Styl użytkownika o nazwie wbudowanego zastępuje go.

| Styl | Animacja | Cel (target) | Dźwięk |
|---|---|---|---|
| Rainbow | szybka tęcza szerokości 20 pt z sześciu pasm stałej szerokości | chmurka | dzwoneczki i „pyk” |
| White Trace | szerokie (20 pt), półprzezroczyste białe pociągnięcie, jak palec kreślący drogę na zaparowanej szybie | brak | brak |
| Blue Whoosh | wziuu! szerokie (20 pt), półprzezroczyste niebieskie machnięcie, które przecina powietrze aż do kursora | brak | machnięcie energetycznym mieczem |
| Golden Thread | nić Ariadny: cienka (5 pt) złota nić, za którą idziesz przez labirynt kodu; gaśnie | magiczny pyłek | brak |
| Rabbit Hop | skok Białego Królika: szybki, wysoki, szeroki (20 pt) różowy sus tam, dokąd uciekł kursor | Biały Królik | gwizdek ślizgowy i „boing” |
| Firefly | świetlik o zmierzchu: cienka (3 pt) zielona poświata, która chwilę się utrzymuje, a potem gaśnie | brak | brak |
| Warp Speed | skok w nadświetlną: dwie cienkie (1.5 pt) proste smugi w kolorze karetki, z jej górnego i dolnego końca, jak gwiazdy rozciągnięte przez skok | kłąb kurzu | brak |

Oba końce każdej linii i tęczy są ucięte wzdłuż kursora (pionowo, jakby kursor je przeciął),
więc nawet gruba linia nie wystaje poza kursor.

### Jak wyglądają

Animacje poniżej rysuje `docs/make_gifs.py` tą samą geometrią i w tym samym tempie co helper,
tylko 3× wolniej (prawdziwe trwają ułamek sekundy). Po zmianie wbudowanego stylu wygeneruj je
ponownie: `python3 docs/make_gifs.py`.

<table>
<tr><td><b>Rainbow</b><br><img src="docs/gifs/rainbow.gif" width="390" alt="Rainbow"></td><td><b>White Trace</b><br><img src="docs/gifs/white-trace.gif" width="390" alt="White Trace"></td></tr>
<tr><td><b>Blue Whoosh</b><br><img src="docs/gifs/blue-whoosh.gif" width="390" alt="Blue Whoosh"></td><td><b>Golden Thread</b><br><img src="docs/gifs/golden-thread.gif" width="390" alt="Golden Thread"></td></tr>
<tr><td><b>Rabbit Hop</b><br><img src="docs/gifs/rabbit-hop.gif" width="390" alt="Rabbit Hop"></td><td><b>Firefly</b><br><img src="docs/gifs/firefly.gif" width="390" alt="Firefly"></td></tr>
<tr><td><b>Warp Speed</b><br><img src="docs/gifs/warp-speed.gif" width="390" alt="Warp Speed"></td></tr>
</table>

### Klucze stylu

| Klucz | Wartości |
|---|---|
| `name` | nazwa widoczna w Choose Style |
| `description` | opcjonalny opis pod nazwą |
| `kind` | `"line"` (jedna linia po łuku), `"streaks"` (dwie proste linie z górnego i dolnego końca karetki) albo `"rainbow"` |
| `color` | tylko linie: `#rrggbb`, `#rrggbbaa` albo `"caret"` (kolor karetki z bieżącego schematu kolorów) |
| `width` | grubość w punktach (tęcza: wszystkich sześciu pasm razem) |
| `opacity` | od 0.05 (prawie niewidoczne) do 1 (pełne) |
| `draw_ms` | czas lotu do nowego miejsca; dźwięki się do niego dopasowują |
| `vanish_ms` | czas znikania po locie |
| `target_vanish_ms` | własny, wolniejszy czas znikania celu po lądowaniu |
| `ending` | tylko linie: `"thin"` (cienieje do zera) albo `"fade"` (gaśnie); w obu przypadkach skraca się od tyłu |
| `arc` | `"low"` albo `"high"` (smugi lecą zawsze prosto) |
| `target` | mała pikselowa figurka w miejscu lądowania, pół wiersza pod kursorem i za linią: `"cloud"` (chmurka), `"rabbit"` (Biały Królik), `"dust"` (kłąb kurzu), `"sparkles"` (magiczny pyłek) albo `"none"` |
| `flight_sound` | w locie: `"whistle"` (gwizdek ślizgowy), `"bells"` (dzwoneczki), `"saber"` (miecz energetyczny) albo `"none"` |
| `target_sound` | przy lądowaniu: `"boing"`, `"pop"` (z celem) albo `"none"` |

Styl bez niektórych kluczy dostaje wartości domyślne swojego rodzaju. Przykład do ustawień
użytkownika:

```json
{
	"style": "Pink Mark",
	"user_styles": [
		{
			"name": "Pink Mark",
			"kind": "line",
			"color": "#ff73b3",
			"width": 12,
			"opacity": 0.5,
			"target": "none",
			"flight_sound": "none",
			"target_sound": "none",
		},
	],
}
```

Dźwięki syntetyzuje helper, nie ma plików dźwiękowych. Gdy rusza się kilka kursorów naraz,
dźwięk powtarza się do czterech razy, za każdym razem o tercję wyżej.

## Pozostałe ustawienia

| Klucz | Domyślnie | Znaczenie |
|---|---|---|
| `pause_on_commands` | `["scroll_lines"]` | Nakładka chowa się, gdy te komendy przewijają widok, i wraca 0,4 s po ostatniej, bez ogona. Dopisz własne komendy, które wewnątrz wywołują `scroll_lines` (dokładne nazwy). |
| `min_distance_em` | `2.5` | Skoki krótsze niż tyle szerokości znaku nie są animowane. |
| `max_cursors` | `10` | Powyżej tylu kursorów animowany jest tylko główny. |
| `only_when_frontmost` | `true` | Chowa nakładkę, gdy Sublime nie jest aplikacją na pierwszym planie. |
| `title_offset` | `"auto"` | Przesunięcie obszaru tekstu w oknie w pionie, w punktach. Zobacz „Problemy”. |
| `crosshair` | `false` | Rysuje krzyżyk kalibracyjny tam, gdzie nakładka widzi kursor. |

## Jak to działa

- `ChaseTheCaret.py` (wtyczka) liczy środki kursorów we współrzędnych okna przez
  `View.text_to_window`, mnoży je przez `ui_scale` i wysyła do helpera jako JSON, jedna
  wiadomość na linię, na jego stdin. Wysyła też wybrany styl ze wszystkimi parametrami.
- `helper/main.swift` (helper) znajduje okno Sublime przez `CGWindowListCopyWindowInfo`,
  kładzie nad nim przezroczyste okno przepuszczające kliknięcia (`NSPanel`) i rysuje animację
  przez Core Animation. Nie potrzebuje uprawnień Nagrywanie ekranu ani Dostępność. Gdy Sublime
  się zamyka, stdin helpera się zamyka i helper też kończy pracę.
- Położenie obszaru tekstu w oknie (wysokość paska tytułu) helper mierzy z Twoich kliknięć
  myszą w tekst. Do tego czasu używa wysokości paska tytułu z AppKit (32 pt na macOS 26),
  a na pełnym ekranie 0.

## Problemy

- **Animacja jest przesunięta w pionie.** Kliknij kilka razy w tekst, żeby helper się
  skalibrował. Jeśli dalej jest źle, włącz `"crosshair": true` i ustaw `title_offset` na liczbę
  punktów (może być ujemna), aż krzyżyk przetnie się na kursorze.
- **Zmienił się kod helpera (np. po `git pull`).** Uruchom **Chase the Caret: Rebuild and
  Restart**. Także wtedy, gdy sam zbudowałeś helper przez `helper/build.sh`.
- **Zmienił się `ui_scale`.** Uruchom Sublime ponownie; wtyczka czyta `ui_scale` raz, przy starcie.

Jeszcze nie sprawdzone: czy Zoom, Meet i Teams pokazują nakładkę przy udostępnianiu całego ekranu.
