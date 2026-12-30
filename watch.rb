#!/usr/bin/env ruby
# frozen_string_literal: true

# Avisa cuando la captura deja de publicar. Cada tramo archivado deja una línea en
# un repositorio público (SOURCE), cada tres horas: si pasan --max-hours sin una
# línea nueva, abre un issue aquí que menciona a quien avisar, y GitHub le manda
# un correo. Mientras siga así, lo recuerda una vez por día; cuando vuelve, lo
# dice y cierra el issue. Cerrarlo a mano detiene los recordatorios.
#
#   ruby watch.rb look --source DUEÑO/REPO --repo DUEÑO/REPO --notify USUARIO [--max-hours 7]
#   ruby watch.rb next --repo DUEÑO/REPO --run ID
#   ruby watch.rb broken --repo DUEÑO/REPO --notify USUARIO --url URL
#   ruby watch.rb works --repo DUEÑO/REPO --notify USUARIO
#
# `next` deja pedida la corrida siguiente: GitHub atrasa muchas horas las
# programadas. `broken` avisa, de la misma forma, que una corrida falló, y `works` lo
# cierra. Con --dry-run, los cuatro solo dicen qué harían.
#
# Solo usa la biblioteca estándar y `gh`, con el token de GH_TOKEN. Un error de la
# API, después de tres intentos, termina con 1.

require 'json'
require 'open3'
require 'optparse'
require 'time'

module BinanceFlow
  class SilenceWatch
    SILENT = 'La captura dejó de publicar'
    BACK = 'La captura volvió a publicar'
    BROKEN = 'El vigía falló'
    FIXED = 'El vigía volvió a mirar'
    # Lo llevan los mensajes que dicen que algo terminó, y ningún otro.
    RETURNED = 'volvió a'
    # El token de Actions. Cualquiera puede abrir un issue con el mismo título.
    AUTHOR = 'github-actions[bot]'
    WORKFLOW = 'actions/workflows/watch.yml'
    HOUR = 3600
    REMIND_AFTER = 24 * HOUR
    # Más adelante que esto, el reloj de una de las dos máquinas está mal.
    CLOCK_MARGIN = HOUR
    # Una corrida que pide la siguiente antes de esto no esperó: sin este piso, un
    # environment sin su espera las encadenaría una tras otra.
    SHORTEST_WAIT = 600
    PAGE = 100
    TRIES = 3

    class Error < StandardError; end

    NEEDS = {
      'look' => %i[source repo notify], 'next' => %i[repo run], 'broken' => %i[repo notify url], 'works' => %i[repo notify]
    }.freeze

    def self.main(arguments)
      options = { max_hours: 7.0 }
      command, *rest = OptionParser.new do |on|
        %i[source repo notify url].each { |name| on.on("--#{name} VALUE") { options[name] = _1 } }
        on.on('--run ID', Integer) { options[:run] = _1 }
        on.on('--max-hours HOURS', Float) { options[:max_hours] = _1 }
        on.on('--dry-run') { options[:dry_run] = true }
      end.parse(arguments)
      needs = NEEDS[command] or raise Error, "expected #{NEEDS.keys.join(', ')}, not #{command.inspect}"
      raise Error, "unexpected #{rest.join(' ')}" if rest.any?

      missing = needs.reject { options[_1] }
      raise Error, "missing --#{missing.join(' --')}" if missing.any?

      run(command, options)
      0
    rescue Error, OptionParser::ParseError => e
      warn "silence_watch: #{e.message}"
      1
    end

    def self.run(command, options)
      watch = new(**options.slice(:repo, :notify, :dry_run))
      case command
      when 'look' then watch.look(options[:source], options[:max_hours])
      when 'next' then watch.ask_next(options[:run])
      when 'broken' then watch.broken(options[:url])
      when 'works' then watch.works
      end
    end
    private_class_method :run

    def initialize(repo:, notify: nil, dry_run: false, now: Time.now, pause: 20)
      @repo = repo
      @notify = notify
      @dry_run = dry_run
      @now = now
      @pause = pause
    end

    def look(source, max_hours)
      last = last_line(source)
      silence = @now - last
      raise Error, "the last line is from the future: #{last.iso8601}" if silence < -CLOCK_MARGIN

      silent = silence > max_hours * HOUR
      puts "last line #{last.iso8601}, #{duration(silence)} ago: #{silent ? 'silent' : 'fine'}"
      if silent
        alert(SILENT, text(last, silence), "sigue sin publicar. #{since(last, silence)}")
      else
        recover(SILENT, BACK, "#{RETURNED} publicar. La línea más nueva es del #{stamp(last)}.")
      end
    end

    # Siempre hay una sola cadena: con otra corrida más nueva en curso, como una
    # lanzada a mano, la siguiente la pide esa.
    def ask_next(run)
      started = Time.iso8601(api("repos/#{@repo}/actions/runs/#{run}")['run_started_at'])
      raise Error, 'this run did not wait: look at the timer of its environment' if @now - started < SHORTEST_WAIT

      patiently do
        newer = api("repos/#{@repo}/#{WORKFLOW}/runs", per_page: PAGE)['workflow_runs']
                .find { _1['id'] > run && _1['status'] != 'completed' }
        next puts("run #{newer['id']} goes on") if newer

        act('ask for the next run') { gh("repos/#{@repo}/#{WORKFLOW}/dispatches", 'POST', ref: 'main') }
      end
    end

    def broken(url)
      alert(BROKEN, <<~TEXT, "sigue fallando: #{url}")
        una corrida del vigía falló, y puede que nadie esté mirando la captura: #{url}

        Vuelve a probar en una hora y, si puede mirar, cierra este aviso. Si en dos horas sigue abierto y no hubo otra corrida, hay que lanzarla a mano:

        `gh workflow run watch.yml --repo #{@repo}`
      TEXT
    end

    # Va al final del job, no en `look`: si lo que falla cada hora es un paso posterior,
    # el aviso se cerraría y se abriría cada vez.
    def works = recover(BROKEN, FIXED, "el vigía #{RETURNED} mirar.")

    private

    # El instante que kant le puso al commit de la línea más nueva.
    def last_line(source)
      commit = api("repos/#{source}/commits", per_page: 1).first or raise Error, "#{source} has no commits"
      Time.iso8601(commit.dig('commit', 'committer', 'date')).utc
    end

    # El aviso en curso, abierto o cerrado a mano. El de algo que ya terminó lleva
    # el otro título.
    def notice(title)
      api("repos/#{@repo}/issues", creator: AUTHOR, state: 'all', per_page: PAGE)
        .find { _1['title'] == title && !_1.key?('pull_request') }
    end

    def alert(title, body, reminder)
      found = notice(title)
      if found.nil?
        act("open the notice: #{title}") do
          api("repos/#{@repo}/issues", 'POST', title: title, body: "@#{@notify}: #{body}")
        end
      elsif found['state'] == 'open' && !told_lately?(found)
        act("remind on ##{found['number']}") { comment(found, reminder) }
      else
        puts "already told on ##{found['number']}, #{found['state']}"
      end
    end

    def told_lately?(issue) = Time.iso8601(issue['created_at']) > day_ago || !last_told(issue).nil?

    # Lo último que el vigía comentó en el aviso en un día, no `updated_at`:
    # cualquiera puede comentar un issue público, y cada comentario atrasaría un día
    # el recordatorio. Con muchos, el del vigía puede no estar en la primera página.
    def last_told(issue)
      told = nil
      (1..).each do |page|
        comments = api("repos/#{@repo}/issues/#{issue['number']}/comments", since: day_ago.iso8601, per_page: PAGE, page: page)
        told = comments.reverse.find { _1.dig('user', 'login') == AUTHOR && Time.iso8601(_1['created_at']) > day_ago } || told
        return told if comments.size < PAGE
      end
    end

    def day_ago = (@now - REMIND_AFTER).utc

    def recover(title, back, message)
      found = notice(title) or return
      act("close ##{found['number']}") do
        # Si el cierre falló en la corrida anterior, ya lo dijo.
        comment(found, message) unless last_told(found)&.fetch('body')&.include?(RETURNED)
        api("repos/#{@repo}/issues/#{found['number']}", 'PATCH', title: back, state: 'closed')
      end
    end

    def text(last, silence)
      <<~TEXT
        la captura dejó de publicar. #{since(last, silence)} Lo normal es una cada tres horas.

        Puede ser la máquina, su red, la captura o el archivador: desde aquí no se distingue.

        Mientras siga así, lo recuerdo una vez por día. Para que no lo recuerde más, cierra este aviso. Cuando vuelva, lo digo aquí.
      TEXT
    end

    def since(last, silence) = "La última línea es del #{stamp(last)}, hace #{duration(silence)}."
    def stamp(time) = time.strftime('%Y-%m-%d %H:%M UTC')

    def duration(seconds)
      hours, minutes = (seconds.to_i.clamp(0..) / 60).divmod(60)
      hours < 48 ? "#{hours} h #{minutes} min" : "#{hours / 24} días y #{hours % 24} h"
    end

    def comment(issue, body) = api("repos/#{@repo}/issues/#{issue['number']}/comments", 'POST', body: "@#{@notify}: #{body}")

    def act(what)
      puts @dry_run ? "would #{what}" : what
      yield unless @dry_run
    end

    # GitHub falla a veces un momento. Un POST no se repite solo: pudo haber llegado.
    def patiently
      tries ||= TRIES
      yield
    rescue Error
      raise if (tries -= 1).zero?

      sleep @pause
      retry
    end

    def api(path, method = 'GET', **fields)
      JSON.parse(method == 'GET' ? patiently { gh(path, method, **fields) } : gh(path, method, **fields))
    rescue JSON::ParserError => e
      raise Error, "#{method} #{path} failed: #{e.message[0, 300]}"
    end

    # Con GET, gh pone los campos en la query.
    def gh(path, method, **fields)
      command = ['gh', 'api', '-X', method, path, *fields.flat_map { |name, value| ['-f', "#{name}=#{value}"] }]
      output, error, status = Open3.capture3(*command)
      raise Error, "#{method} #{path} failed: #{error.strip[0, 300]}" unless status.success?

      output
    rescue SystemCallError => e
      raise Error, "#{method} #{path} failed: #{e.message[0, 300]}"
    end
  end
end

exit BinanceFlow::SilenceWatch.main(ARGV) if $PROGRAM_NAME == __FILE__
