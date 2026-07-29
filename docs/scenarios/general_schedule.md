# Ogólny Harmonogram Spotkań

Poniższy wykres przedstawia pełny harmonogram wydarzeń na dzień 30 Lipca 2026 r.

```mermaid
gantt
    title Harmonogram - Czwartek 30 Lipca 2026 (8:00 - 16:00)
    dateFormat  YYYY-MM-DD HH:mm
    axisFormat  %H:%M

    section 08:00-09:00 (Pary: Architektura)
    U1 vs U2 (Monolit vs Moduly)            :active, p1_1, 2026-07-30 08:00, 60m
    U3 vs U4 (SQL vs NoSQL)                 :active, p1_2, 2026-07-30 08:00, 60m
    U5 vs U6 (REST vs GraphQL)              :active, p1_3, 2026-07-30 08:00, 60m
    U7 vs U8 (Docker vs Podman)             :active, p1_4, 2026-07-30 08:00, 60m
    U9 vs U10 (TDD vs BDD)                  :active, p1_5, 2026-07-30 08:00, 60m
    U11 vs U12 (Python vs Go)               :active, p1_6, 2026-07-30 08:00, 60m
    U13 vs U14 (GitHub vs GitLab)           :active, p1_7, 2026-07-30 08:00, 60m
    U15 vs U16 (Cloud vs On-Premise)        :active, p1_8, 2026-07-30 08:00, 60m

    section 09:00-10:00 (Tria: Frontend/Backend)
    G1: U1,U2,U3 (React vs Vue vs Angular)  :active, g1_1, 2026-07-30 09:00, 60m
    G2: U4,U5,U6 (Postgres vs Mongo vs Redis):active, g2_1, 2026-07-30 09:00, 60m
    G3: U7,U8,U9 (AWS vs Azure vs GCP)      :active, g3_1, 2026-07-30 09:00, 60m
    G4: U10,U11,U12 (Linux vs Mac vs Windows):active, g4_1, 2026-07-30 09:00, 60m
    G5: U13,U14,U15 (K8s vs Swarm vs Nomad) :active, g5_1, 2026-07-30 09:00, 60m
    U16 (Audytor/Obserwator)                :crit, obs1, 2026-07-30 09:00, 60m

    section 10:00-11:00 (Kwartety: DevOps)
    K1: U1,U2,U3,U4 (Strategy: CI/CD Pipeline)   :active, k1, 2026-07-30 10:00, 60m
    K2: U5,U6,U7,U8 (Security: OAuth vs JWT)     :active, k2, 2026-07-30 10:00, 60m
    K3: U9,U10,U11,U12 (Monitoring: Prom vs ELK)   :active, k3, 2026-07-30 10:00, 60m
    K4: U13,U14,U15,U16 (Testing: Unit vs E2E)     :active, k4, 2026-07-30 10:00, 60m

    section 11:00-12:00 (Mieszane Pary)
    U1 vs U16 (AI w Kodowaniu)              :active, p2_1, 2026-07-30 11:00, 60m
    U2 vs U15 (Microfrontends)              :active, p2_2, 2026-07-30 11:00, 60m
    U3 vs U14 (Serverless vs VM)            :active, p2_3, 2026-07-30 11:00, 60m
    U4 vs U13 (Agile vs Waterfall)          :active, p2_4, 2026-07-30 11:00, 60m
    U5 vs U12 (Clean Code)                  :active, p2_5, 2026-07-30 11:00, 60m
    U6 vs U11 (ORM vs Raw SQL)              :active, p2_6, 2026-07-30 11:00, 60m
    U7 vs U10 (Monorepo vs Multi-repo)      :active, p2_7, 2026-07-30 11:00, 60m
    U8 vs U9 (Scrum vs Kanban)              :active, p2_8, 2026-07-30 11:00, 60m

    section 12:00-13:00 (Integracja & Praca Hybrydowa)
    U1 (Lider: Otwarcie i cele)               :active, int1, 2026-07-30 12:00, 20m
    U2..U4 (Frakcja Aktywna: Góry/Kajaki)      :active, int2, 2026-07-30 12:10, 30m
    U8..U10 (Ewangeliści 100% Remote)         :active, int3, 2026-07-30 12:10, 40m
    U5..U7 (Frakcja Relaks: SPA/Ognisko)       :active, int4, 2026-07-30 12:25, 30m
    U11..U13 (Zwolennicy Biura / Hybrydy)      :active, int5, 2026-07-30 12:25, 35m
    U14,U15 (Logistyka i Budżet)              :done, int6, 2026-07-30 12:00, 60m
    U16 (Ankieta i Podsumowanie)              :crit, int7, 2026-07-30 12:40, 20m

    section 13:00-14:00 (Oktawy: 2x8 Botow)
    Sekcja A: U1..U8 (Standaryzacja API)    :active, okt1, 2026-07-30 13:00, 60m
    Sekcja B: U9..U16 (Bezpieczeństwo A/V)  :active, okt2, 2026-07-30 13:00, 60m

    section 14:00-15:00 (Tria)
    G1: U1,U2,U3 (Kafka vs RabbitMQ vs SQS)  :active, g1_2, 2026-07-30 14:00, 60m
    G2: U4,U5,U6 (Tailwind vs Bootstrap)     :active, g2_2, 2026-07-30 14:00, 60m
    G3: U7,U8,U9 (Nginx vs Traefik vs Caddy) :active, g3_2, 2026-07-30 14:00, 60m
    G4: U10,U11,U12 (Vite vs Webpack)        :active, g4_2, 2026-07-30 14:00, 60m
    G5: U13,U14,U15 (Flutter vs React Native):active, g5_2, 2026-07-30 14:00, 60m
    U16 (Obserwator Zmian)                   :crit, obs2, 2026-07-30 14:00, 60m

    section 15:00-16:00 (Town Hall)
    Wszyscy (U1..U16): Prezentacja Projektu  :crit, th1, 2026-07-30 15:00, 60m
```

## Lista Scenariuszy

1. [01 - Pary: Architektura](./01-pary-architektura.md) (08:00 - 09:00)
2. [02 - Tria: Frontend/Backend](./02-tria-frontend-backend.md) (09:00 - 10:00)
3. [03 - Kwartety: DevOps](./03-kwartety-devops.md) (10:00 - 11:00)
4. [04 - Mieszane Pary](./04-mieszane-pary.md) (11:00 - 12:00)
5. [05 - Integracja i Praca Hybrydowa](./05-integracja-praca-hybrydowa.md) (12:00 - 13:00)
6. [06 - Oktawy: 2x8 Botów](./06-oktawy.md) (13:00 - 14:00)
7. [07 - Tria: Architektura i Narzędzia](./07-tria-narzedzia.md) (14:00 - 15:00)
8. [08 - Town Hall](./08-town-hall.md) (15:00 - 16:00)