;=======================================================================================
; OVLNAV string pool.
;
; Strings referenced only by the navigation screens (galactic chart, local
; chart, system data, chart distance). Included from ovl_nav.asm at the end
; of the overlay PRG so resident never pays for these bytes.
;=======================================================================================

;---------------------------------------------------------------------------------------
; Chart titles + chart-distance suffix.
;---------------------------------------------------------------------------------------
gal_chart_title:         .text "GALACTIC CHART   1", $00
gal_chart_distance_label:.text "Distance:", $00
gal_chart_distance_field_blank:.text "       ", $00
local_chart_title:       .text "SHORT RANGE CHART", $00
status_light_years_suffix: .text " Light Years", $00

;---------------------------------------------------------------------------------------
; System Data page (key 6).
;---------------------------------------------------------------------------------------
data_title_prefix:       .text "DATA ON ", $00
data_economy_label:      .text "Economy:", $00
data_government_label:   .text "Government:", $00
data_tech_label:         .text "Tech.Level:", $00
data_population_label:   .text "Population:", $00
data_productivity_label: .text "Gross Productivity: ", $00
data_radius_label:       .text "Average Radius: ", $00
data_billion_suffix:     .text "Billion", $00
data_m_cr_suffix:        .text " M CR", $00
data_km_suffix:          .text " km", $00
data_species_human:      .text "(Human Colonials)", $00
data_species_alien:      .text "(Alien Species)", $00
data_desc_1:             .text "Lave is most  famous  for  its", $00
data_desc_2:             .text "vast  rain  forests  and  the", $00
data_desc_3:             .text "Lavian tree grub.", $00
data_desc_pending:       .text "Description generation pending.", $00

data_ec_0:  .text "Rich Industrial", $00
data_ec_1:  .text "Average Industrial", $00
data_ec_2:  .text "Poor Industrial", $00
data_ec_3:  .text "Mainly Industrial", $00
data_ec_4:  .text "Mainly Agricultural", $00
data_ec_5:  .text "Rich Agricultural", $00
data_ec_6:  .text "Average Agricultural", $00
data_ec_7:  .text "Poor Agricultural", $00

data_gov_0: .text "Anarchy", $00
data_gov_1: .text "Feudal", $00
data_gov_2: .text "Multi-Government", $00
data_gov_3: .text "Dictatorship", $00
data_gov_4: .text "Communist", $00
data_gov_5: .text "Confederacy", $00
data_gov_6: .text "Democracy", $00
data_gov_7: .text "Corporate State", $00
