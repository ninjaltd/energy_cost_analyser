# energy_cost_analyser

This script analyses energy usage data from an InfluxDB v1 database and runs TCO calculations on various different fixed or TOU market energy plans.  

It will also look at an additional SQL database which contains the AEMO spot prices and calculate the TCO of amber energy wholesale pricing versus other market plans.   An SQL dump of this database is included in the repo with a couple of the last years data sets.

A very simple model for simulating battery charging and discharging is also included in the script.

Configuration of the influx and SQL credentials is done within config.yml.   Configuration of the plans, rates, and simulated battery charge/discharge are done within the ruby script itself inside constants at the beginning of the file.


