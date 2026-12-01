# Benchmarki walidatorów OpenAPI w Lua

Zwięzła polska wersja [README.md](README.md). Szczegóły, uzasadnienia i opis wszystkich skryptów
są w wersji angielskiej.

Benchmark mierzy walidator Lua API Genie (`apigenie.openapi`) na tych samych żądaniach,
odpowiedziach i schematach co otwarte walidatory dla OpenResty i Konga oraz natywny walidator C++
API Genie. Wszystko, czego potrzebuje, podaje się w wierszu poleceń albo w `LUA_PATH`. Nic nie
sięga poza `packages/lua/`.

## Co jest porównywane

Walidatory żądań:

| Walidator | Dokumenty | Odpowiedzi |
| --- | --- | --- |
| API Genie (Lua) | OpenAPI 3.0, 3.1, Swagger 2.0 | tak |
| API Genie (C przez FFI LuaJIT, `packages/c`) | OpenAPI 3.0, 3.1, Swagger 2.0 | tak |
| lua-resty-openapi-validator (api7, Apache APISIX) | OpenAPI 3.0, 3.1 (jako draft 7) | nie |
| lua-oasvalidator (nakładka na cpp-oasvalidator) | OpenAPI 3.x, tylko JSON | nie |
| API Genie (natywny C++, `contract_check --bench`) | OpenAPI 3.0, 3.1, 3.2, Swagger 2.0 | tak |

Walidatory schematów, które sprawdzają treść żądań:

| Walidator | Dialekty |
| --- | --- |
| API Genie (Lua), `compile_schema` | OpenAPI 3.0, 3.1 |
| API Genie (C przez FFI), `compile_schema` | OpenAPI 3.0, 3.1 |
| jsonschema (api7) | draft 4, 6, 7 |
| lua-resty-ljsonschema (Kong) | draft 4, 6, 7 |
| API Genie (natywny C++, `jv_schema_check --bench`) | OpenAPI 3.0, 3.1 |

Wtyczka OAS Validation Konga jest tylko w wersji Enterprise i nie jest otwarta, dlatego jej tu nie
ma.

## Obciążenia

`make-workload.lua` tworzy przypadki z dowolnego dokumentu OpenAPI lub Swagger. Dla każdej
operacji, najwyżej 40, powstaje poprawne żądanie, jego błędne warianty oraz poprawna i błędne
odpowiedzi. Scenariusze to `request-valid`, `request-invalid`, `request-unrouted`,
`response-valid` i `response-invalid`. Żądania, odpowiedzi i schematy są mierzone osobno.

Dokumenty w raporcie:

- Carpet Express w wersjach OpenAPI 3.0, 3.1 i Swagger 2.0,
- RealWorld Conduit,
- opis API GitHuba z 1281 operacjami, pobierany przez `fetch-github.sh`.

`run.sh --stress` dodaje syntetyczne dokumenty OpenAPI 3.1 z `make-stress.lua`, każdy obciążający
jedną część walidatora: małą treść (`stress-small`), duże tablice od 1,8 do 185 KB
(`stress-large`), `patternProperties` z 20 i 200 kluczami (`stress-pattern-properties`) oraz
`pattern` i `format` na wielu polach i parametrach (`stress-regex`). Błąd jest na początku albo na
samym końcu treści, a raport ma tabelę dla każdego przypadku.

## Uczciwe porównanie

- Każdy walidator dostaje te same przypadki w swoim formacie wejściowym, przygotowane przed
  pomiarem.
- Dokument jest kompilowany raz, poza pomiarem. Czas kompilacji jest podawany osobno.
- Każdy walidator działa w osobnym procesie. Najpierw się rozgrzewa, potem każdy przypadek jest
  mierzony osobno. Raport podaje średnią i medianę.
- Walidatory Lua działają w LuaJIT OpenResty z API `ngx`, tak jak w Kongu.
- Drugi pomiar odbywa się z zimną pamięcią podręczną procesora. Przed każdym sprawdzeniem
  nadpisywane są 2 MB (`--cold-kb`). Ten wynik jest bliższy pracy bramki pod obciążeniem.
- Kolumna „Expected” liczy werdykty zgodne z oczekiwanymi. Walidator, który czegoś nie sprawdza,
  jest szybszy, a ta kolumna to pokazuje.
- Śmieci i pamięć są liczone na stercie Lua. Dla walidatora C pamięć obejmuje też to, co kompilacja
  zostawiła na stercie C („C n”); kodu JIT PCRE2 nie liczy.

Pojedyncze przebiegi różnią się o około 10%. Porównuj mediany co najmniej trzech przebiegów.

## Uruchomienie na Macu

Wszystko trafia do `~/Developer/api-tools-build`, a repozytorium jest w `~/Developer/api-tools`.
Na Linuksie zamiast pakietów Homebrew zainstaluj `nginx-core libnginx-mod-http-lua lua-resty-core
libpcre3-dev libyaml-dev luarocks` i pomiń `--lua-dir`, `YAML_DIR` oraz `PCRE_DIR`.

### 1. Przygotowanie, jednorazowo

```sh
brew install openresty/brew/openresty luarocks libyaml pcre
cd ~/Developer/api-tools/packages/lua
B=~/Developer/api-tools-build/lua-bench
tree=$B/rocks
LUADIR="$(brew --prefix openresty)/luajit"
for rock in lua-cjson lyaml lua-resty-openapi-validator jsonschema lua-resty-ljsonschema oasvalidator; do
  CMAKE_POLICY_VERSION_MINIMUM=3.5 luarocks --lua-version 5.1 --lua-dir="$LUADIR" --tree "$tree" install "$rock" \
    YAML_DIR="$(brew --prefix libyaml)" PCRE_DIR="$(brew --prefix pcre)"
done
bench/fetch-github.sh $B/specs
```

`YAML_DIR` i `PCRE_DIR` wskazują biblioteki z Homebrew, których luarocks sam nie znajduje na Apple
Silicon. Jeśli instalacja paczki nadal się nie powiedzie, jej log podaje, której zmiennej brakuje.
`CMAKE_POLICY_VERSION_MINIMUM=3.5` jest potrzebne dla `oasvalidator`, bo jego pliki CMake są
starsze niż CMake 4.

### 2. Walidator natywny, opcjonalnie

```sh
cd ~/Developer/api-tools
cmake --preset macos-release
cmake --build --preset macos-release --target contract_check jv_schema_check
cd packages/lua
```

Bez tego kroku pomiń `--tools` w poleceniach poniżej.

Walidator C (`packages/c`) wymaga zbudowanej biblioteki jako `apigenie/openapi/native_c.so` w
`LUA_CPATH` i `packages/c/lua` w `LUA_PATH`; polecenia są w README.md („Running it”). Bez nich
raport podaje, że nie jest zainstalowany.

### 3. Trzy przebiegi

Polecenia uruchamiaj w `packages/lua/`:

```sh
B=~/Developer/api-tools-build/lua-bench
tree=$B/rocks
export ROCKS_TREE="$tree"
export LUA_PATH="$tree/share/lua/5.1/?.lua;$tree/share/lua/5.1/?/init.lua"
export LUA_CPATH="$tree/lib/lua/5.1/?.so"
for r in 1 2 3; do
  bench/run.sh --out $B/run$r --seconds 2 --tools ~/Developer/api-tools-build/release \
    ../../data/fixtures/openapi/carpet-express.openapi-30.yaml \
    ../../data/fixtures/openapi/carpet-express.openapi-31.yaml \
    ../../data/fixtures/openapi/carpet-express.swagger-20.yaml \
    ../../tests/real_world/openapi-real-world.yaml \
    $B/specs/api.github.com.json
done
```

Każdy przebieg zapisuje raport w `$B/run<N>/report.md`. Porównuj mediany z trzech raportów.
Walidator, którego nie zainstalowano albo który odrzucił dokument, jest w raporcie oznaczony wraz
z powodem, a reszta pomiarów trwa dalej.

### 4. Porównanie z inną wersją, opcjonalnie

W tej samej powłoce co krok 3:

```sh
git -C ~/Developer/api-tools worktree add ~/Developer/api-tools-build/before <commit>
OLD=~/Developer/api-tools-build/before/packages/lua/api-genie-openapi/src
run=$B/run1
bench/run-lua.sh bench/answers.lua --lib $OLD $run/workloads > $B/answers-before.txt
bench/run-lua.sh bench/answers.lua $run/workloads > $B/answers-after.txt
diff $B/answers-before.txt $B/answers-after.txt && echo "same answers"
mkdir -p $B/turns
for i in 1 2 3 4 5 6; do
  for w in $run/workloads/*.requests.json $run/workloads/*.responses.json; do
    bench/run-lua.sh bench/bench.lua --validator apigenie --workload "$w" --lib $OLD > "$B/turns/before-$i.$(basename "$w")"
    bench/run-lua.sh bench/bench.lua --validator apigenie --workload "$w" > "$B/turns/after-$i.$(basename "$w")"
  done
done
```

Obie wersje muszą dawać identyczne odpowiedzi. Każdy plik w `turns/` zawiera czas każdego
przypadku w nanosekundach. Porównuj mediany średnich.

## Zmiana, która ma przyspieszyć bibliotekę

- Najpierw testy i JSON Schema Test Suite (`../README.md`), potem `answers.lua`. Odpowiedzi
  sprawdź też z opcjami `--lazy --share`. Wszystkie wersje muszą odpowiadać tak samo.
- Potem pomiar obu wersji na zmianę, jak w kroku 4. Porównuj mediany wierszy „all requests” i
  „all responses”.
- `profile.lua --mode v` pokazuje, ile czasu przypada na kod skompilowany, interpreter i odśmiecacz.
  `traces.lua` pokazuje ścieżki (traces), które LuaJIT zbudował i porzucił.
- Trzy rzeczy kosztują więcej, niż się wydaje:
  - pętle wykonywane zwykle raz lub dwa razy, bo LuaJIT ich nie kompiluje,
  - śmieci, bo odśmiecacz zajmuje około ćwierci czasu poprawnego żądania,
  - ponad 14 wartości żywych naraz, bo x86-64 ma 14 rejestrów ogólnych. Taka gałąź zostaje w
    interpreterze („register coalescing too complex”). Pomaga mniej zmiennych lokalnych żywych
    między wywołaniami: czytaj pole tam, gdzie jest potrzebne, zamykaj blok `do ... end` przed
    wywołaniem, wydzielaj fazy do osobnych funkcji.

```sh
bench/run-lua.sh bench/traces.lua --validator apigenie --workload "$run/workloads/api.github.com.requests.json"
bench/run-lua.sh bench/profile.lua --validator apigenie --workload "$run/workloads/api.github.com.requests.json" \
  --scenario request-valid --mode vF
```

Z modułem lua dla nginx dodaj do `LUA_PATH` katalog LuaJIT
(`/usr/share/luajit-2.1.0-beta3/?.lua` na Debianie i Ubuntu).
