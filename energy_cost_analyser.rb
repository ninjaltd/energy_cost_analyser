#!/usr/bin/ruby
#
# Copyright (C) 2025 Patrick Cole - All Rights Reserved
# You may use, distribute and modify this code under the
# terms of the GPLv3 License
#
require 'influxdb'
require 'time'
require 'pp'
require 'sequel'
require 'yaml'

TIME_START = Time.parse('2024-08-01 00:00:00')
TIME_END = Time.parse('2025-08-01 00:00:00')
TIME_START_UTC = TIME_START.utc.strftime("%Y-%m-%d %H:%M:%S")
TIME_END_UTC = TIME_END.utc.strftime("%Y-%m-%d %H:%M:%S")

RATE_TOU_OLD = {
  peak:      [   7..8, 17..19 ],
  shoulder:  [  9..16, 20..21 ],
  offpeak:   [   0..6, 22..23 ],
}
RATE_TOU_NEW = {
  peak:      [ 7..8, 17..20 ],
  solarsoak: [ 11..15 ],
  offpeak:   [ 21..23, 0..6, 9..10, 15..16 ]
}
RATE_FIXED = {
  fixed:      [ 0..23 ]
}

AMBER_DAILY_SUBSCRIPTION = (25.0 / 30)
AMBER_ENERGY = {
  export_margin: 0.022,
  import_margin: 0.0341
}

INVERTER_LIMIT = 22  # kWp

SIMULATED_BATTERY_MAX_CAPACITY = 46

SIMULATED_BATTERY_SELF_CONSUMPTION_HOURS = {
  7  => true,
  8  => true,
  16  => true,
  17  => true,
  18  => true,
  19  => true,
  20  => true,
  21  => true,
  22  => true,
  23  => true,
}
SIMULATED_BATTERY_SELF_CONSUMPTION_DAILY_LIMIT = 5000

SIMULATED_BATTERY_EXPORT = {
  17  => 15,
  18  => 15,
}

SIMULATED_BATTERY_CHARGE_HOURS = {
#  2 => {:solar=>0,:grid=>3},
#  3 => {:solar=>0,:grid=>3},
  9 => {:solar=>0},
  10 => {:solar=>0},
  11 => {:solar=>0},
  12 => {:solar=>0},
  13 => {:solar=>0},
  14 => {:solar=>0},
  15 => {:solar=>0},
}

NO_EXPORT_HOURS = {
#  11 => true,
#  12 => true,
#  13 => true,
#  14 => true
}


ENERGY_PLANS = {
  'Amber / EvoEnergy / 017 New Residential TOU Network' => {
    _wholesale:         AMBER_ENERGY,
    _rate_types:        RATE_TOU_NEW,
    supply:             AMBER_DAILY_SUBSCRIPTION + 0.5174,
    peak:               0.16184,
    solarsoak:          0.0361,
    offpeak:            0.05665 },
#  'Amber / EvoEnergy / 011 Residential Basic Network' => {
#    _wholesale:         AMBER_ENERGY,
#    _rate_types:        RATE_FIXED,
#    supply:             AMBER_DAILY_SUBSCRIPTION + 0.5174,
#    fixed:              0.09702 },
  'ActewAGL Value Plan' => { 
    supply:             0.814,
    export:             0.06, 
    peak:               0.2914,
    shoulder:           0.231,
    offpeak:            0.2010
  },
  'ActewAGL Direct Saver' => { 
    _rate_types:        RATE_FIXED,
    supply:             1.144,
    export:             0.065, 
    fixed:              0.3003
  },
  'ActewAGL Simple Saver' => { 
    _rate_types:        RATE_FIXED,
    supply:             1.205050,
    export:             0.065, 
    fixed:               0.306108
  },
  'ActewAGL Standard Plan' => { 
    _rate_types:        RATE_FIXED,
    supply:             1.331,
    export:             0.060, 
    fixed:              0.35881
  },
  'Origin Affinity Variable' => { 
    supply:             0.111551,
    export:             0.05, 
    peak:               0.26642, 
    shoulder:           0.26642, 
    offpeak:            0.26642
  },
  'Origin Go Variable' => { 
    _rate_types:        RATE_FIXED,
    supply:             1.1156,
    export:             0.05, 
    fixed:              0.2665 
  },
  'Origin Go Solar Variable' => { 
    supply:             1.2918,
    export:             0.05, 
    export_under_cap:   0.07, 
    export_cap_kwh:     8,
    peak:               0.3086, 
    shoulder:           0.3086, 
    offpeak:            0.3086
  }
}

config ||= YAML.load_file(File.expand_path('~/.config/energy_cost_analyser/config.yml')) rescue nil
config ||= YAML.load_file('config.yml') rescue nil
raise "Could not load config.yml" if config.nil?

begin
	$energydb = Sequel.connect(
	  adapter:  config['database']['energy_market']['adapter'],
    database: config['database']['energy_market']['database'],
    host: config['database']['energy_market']['host'],
    port: config['database']['energy_market']['port'],
    max_connections: config['database']['energy_market']['max_connections'],
    user: config['database']['energy_market']['user'],
    password: config['database']['energy_market']['password'],
  )

rescue => e
	print "An error occurred connecting to the energy market database server\nError code: #{$!}\n"
	exit -1
end

energy_buy_price = {}
energy_sell_price = {}

$energydb["select min(date_trunc('hour', settlementdate)) as settlementdate, round(avg(rrp)/1000,2) as rrp from energy_prices group by date_trunc('hour', settlementdate) order by settlementdate"].each do |data|
  rrp = data[:rrp].to_f
  energy_buy_price[data[:settlementdate].strftime("%Y-%m-%d %H:%M")] = rrp.round(3)
  energy_sell_price[data[:settlementdate].strftime("%Y-%m-%d %H:%M")] = rrp.round(3)
end

database = 'openhab_db'
influxdb = InfluxDB::Client.new database,
  username: config['database']['influx']['username'],
  password: config['database']['influx']['password']

energy = Hash.new { |h,k| h[k] = {} }

influxdb.query "SELECT integral(\"value\", 1h)  / 1000 FROM \"Grid_Consumption\" WHERE time >= '#{TIME_START_UTC}' AND time < '#{TIME_END_UTC}' GROUP BY time(1h)" do |name, tags, values|
  values.each do |val|
    t = Time.parse(val['time']).getlocal
    energy[t][:import] = val['integral']
  end
end

influxdb.query "SELECT integral(\"value\", 1h)  / 1000 FROM \"Solar_Feed_In\" WHERE time >= '#{TIME_START_UTC}' AND time < '#{TIME_END_UTC}'  GROUP BY time(1h)" do |name, tags, values|
  values.each do |val|
    t = Time.parse(val['time']).getlocal
    energy[t][:export] = val['integral']
  end
end

influxdb.query "SELECT integral(\"value\", 1h)  / 1000 FROM \"Self_Consumption\" WHERE time >= '#{TIME_START_UTC}' AND time < '#{TIME_END_UTC}'  GROUP BY time(1h)" do |name, tags, values|
  values.each do |val|
    t = Time.parse(val['time']).getlocal
    energy[t][:selfcons] = val['integral']
  end
end

influxdb.query "SELECT integral(\"value\", 1h)  / 1000 FROM \"Solar_Total_Gen_Power\" WHERE time >= '#{TIME_START_UTC}' AND time < '#{TIME_END_UTC}'  GROUP BY time(1h)" do |name, tags, values|
  values.each do |val|
    t = Time.parse(val['time']).getlocal
    energy[t][:solargen] = val['integral']
  end
end

plan_cost = Hash.new { |h,k| h[k] = 0.0 }
plan_data = Hash.new { |h,k| h[k] = Hash.new { |h,k| h[k] = 0.0 } }
plan_day_export = Hash.new { |h,k| h[k] = Hash.new { |h2,k2| h2[k2] = 0.0 } }
supply_charged = Hash.new { |h,k| h[k] = {} }
battery_selfconsumed = Hash.new { |h,k| h[k] = 0.0 }
battery_charge = Hash.new { |h,k| h[k] = 0.0 }
plan_hour_totals = Hash.new { |h,k| h[k] = Hash.new { |h,k| h[k] = {} } }

energy.each do |t, data|
  data[:export] ||= 0.0
  data[:import] ||= 0.0
  data[:selfcons] ||= 0.0
  data[:solargen] ||= 0.0

  day = t.strftime("%Y-%m-%d")
    
  # Simulate battery charging
  if allowed_sources = SIMULATED_BATTERY_CHARGE_HOURS[t.hour]
    # Always try to use solar first !!
    if allowed_sources[:solar]
      for source in [:export,:selfcons]
        if data[source] > 0
          charge_amount = (battery_charge[day] + data[source]) > SIMULATED_BATTERY_MAX_CAPACITY ? (SIMULATED_BATTERY_MAX_CAPACITY - battery_charge[day]) : data[source]
          battery_charge[day] += charge_amount
          data[source] -= charge_amount
        end
      end
    end
    # Fall back to importing from grid if allowed
    if capacity_to_import = allowed_sources[:grid]
      capacity_to_import = INVERTER_LIMIT if capacity_to_import > INVERTER_LIMIT
      charge_amount = (battery_charge[day] + capacity_to_import) > SIMULATED_BATTERY_MAX_CAPACITY ? (SIMULATED_BATTERY_MAX_CAPACITY - battery_charge[day]) : capacity_to_import

      battery_charge[day] += charge_amount
      data[:import] += charge_amount
    end
  end

  # Simulate self consumption and export from battery during peak hours
  if battery_charge[day] > 0
    if (bat_export = SIMULATED_BATTERY_EXPORT[t.hour]) && (bat_export > 0) 
      capacity_to_export = bat_export > battery_charge[day] ? battery_charge[day] : bat_export
      data[:export] += capacity_to_export
      battery_charge[day] -= capacity_to_export
    end
    if SIMULATED_BATTERY_SELF_CONSUMPTION_HOURS[t.hour] && (battery_selfconsumed[day] <= SIMULATED_BATTERY_SELF_CONSUMPTION_DAILY_LIMIT)
      orig_import = data[:import]
      capacity_to_selfcons = SIMULATED_BATTERY_SELF_CONSUMPTION_DAILY_LIMIT - battery_selfconsumed[day]
      capacity_to_selfcons = battery_charge[day] if capacity_to_selfcons > battery_charge[day]
      data[:import] -= capacity_to_selfcons
      if data[:import] < 0
        battery_selfconsumed[day] += orig_import
        battery_charge[day] -= orig_import
        data[:import] = 0
      else
        battery_selfconsumed[day] += capacity_to_selfcons
        battery_charge[day] -= orig_import
      end
    end
  end

  ENERGY_PLANS.each do |name, rates|
    rate_types = rates[:_rate_types] || RATE_TOU_OLD
    rate_type = rate_types.find { |name, times| times.any? { |trange| trange.include? t.hour } }
    rate = rates[rate_type.first]
    raise "Couldn't find rate type '#{rate_type.first}' in energy plan #{name}" if rate.nil?

    if !supply_charged[name][day]
      plan_cost[name] += rates[:supply]
      supply_charged[name][day] = true
    end

    ##p [t, name, rate_type, rate, data[:export] * rates[:export], data[:import] * rate]

    if rates[:_wholesale]
      if market_buy_price = energy_buy_price[t.strftime("%Y-%m-%d %H:%M")]
        real_buy_price = (market_buy_price + rate + rates[:_wholesale][:import_margin])
        cost = real_buy_price * data[:import]
        plan_cost[name] += cost
        plan_data[name][:import_cost] += cost
        plan_data[name][:import_vol] += data[:import]
        plan_hour_totals[name][t.hour][:import] ||= 0.0
        plan_hour_totals[name][t.hour][:avg_import] ||= 0.0
        plan_hour_totals[name][t.hour][:total_import_price_count] ||= 0
        plan_hour_totals[name][t.hour][:import] += cost
        plan_hour_totals[name][t.hour][:avg_import] += real_buy_price
        plan_hour_totals[name][t.hour][:total_import_price_count] += 1
      else
        print "ERR: No market buy price data found for #{t}\n"
      end
      if market_sell_price = energy_sell_price[t.strftime("%Y-%m-%d %H:%M")]
        plan_hour_totals[name][t.hour][:export] ||= 0.0
        plan_hour_totals[name][t.hour][:avg_export] ||= 0.0
        plan_hour_totals[name][t.hour][:total_export_price_count] ||= 0
        next if NO_EXPORT_HOURS[t.hour]
        real_sell_price = (market_sell_price - rates[:_wholesale][:export_margin])
        cost = real_sell_price * data[:export]
        plan_cost[name] -= cost
        plan_data[name][:export_cost] -= cost
        plan_data[name][:export_vol] += data[:export]
        plan_hour_totals[name][t.hour][:export] -= cost
        plan_hour_totals[name][t.hour][:avg_export] -= real_sell_price
        plan_hour_totals[name][t.hour][:total_export_price_count] += 1
      else
        print "ERR: No market sell price data found for #{t}\n"
      end
    else
      plan_cost[name] += data[:import] * rate
      plan_day_export[name][day] += data[:export] 
      if !NO_EXPORT_HOURS[t.hour]

        if rates[:export_cap_kwh] && rates[:export_under_cap]
          if plan_day_export[name][day] >= rates[:export_cap_kwh]
            #p "#{day} OVER CAP #{plan_day_export[name][day]} >= #{rates[:export_cap_kwh]} * #{rates[:export]}"
            plan_cost[name] -= (data[:export] * rates[:export])
          else
            #p "#{day} UNDER CAP #{data[:export]} * #{rates[:export_under_cap]}"
            plan_cost[name] -= (data[:export] * rates[:export_under_cap])
          end
        else
          plan_cost[name] -= (data[:export] * rates[:export])
        end
      end
    end
  end
end

print "Energy cost breakdown for period #{TIME_START.localtime} to #{TIME_END.localtime} ...\n"
print "\n"
print "** Per-Plan Costs **\n"
print "\n"

plan_cost.sort_by{|plan,cost| cost}.each do |plan, cost|
  print sprintf("%-55s $ %10.02f", plan, cost) + "\n"
end

plan_hour_totals.each do |plan, hour_data|
  print "\n"
  print "** #{plan} -- Hourly Cost Totals **\n"
  print "\n"
  sum_export_price = 0.0
  sum_import_price = 0.0
  vol_import = 0.0
  vol_export = 0.0
  hour_data.sort_by(&:first).each do |hour, hour_cost|
    hour_cost[:avg_export] = hour_cost[:avg_export] / hour_cost[:total_export_price_count]
    hour_cost[:avg_import] = hour_cost[:avg_import] / hour_cost[:total_import_price_count]
    sum_export_price += hour_cost[:avg_export] * hour_cost[:export]
    sum_import_price += hour_cost[:avg_import] * hour_cost[:import]
    vol_export += hour_cost[:export]
    vol_import += hour_cost[:import]
    print sprintf("Hour %-4s | import: $ %8.2f ($ %6.3f /kWh)  | export: $ %8.2f ($ %5.3f /kWh) \n", hour, hour_cost[:import], hour_cost[:avg_import], hour_cost[:export], hour_cost[:avg_export])
  end
  print "------------------------------------------------------------------------------------------\n"
  #print sprintf("VWAP      | import:            ($ %6.3f /kWh)  | export:            ($ %5.3f /kWh) \n", sum_import_price / vol_import, sum_export_price / vol_export)
  print sprintf("VWAP      | import:            ($ %6.3f /kWh)  | export:            ($ %5.3f /kWh) \n", plan_data[plan][:import_cost] / plan_data[plan][:import_vol], plan_data[plan][:export_cost] / plan_data[plan][:export_vol])
end
