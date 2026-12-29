#!/usr/bin/env ruby
# frozen_string_literal: true

# Avisa cuando la captura deja de publicar. Cada tramo archivado deja una línea en
# un repositorio público (SOURCE), cada tres horas: si pasan --max-hours sin una
# línea nueva, abre un issue aquí que menciona a quien avisar, y GitHub le manda
# un correo. Mientras siga así, lo recuerda una vez por día; cuando vuelve, lo
# dice y cierra el issue. Cerrarlo a mano detiene los recordatorios.
#
#   ruby watch.rb --source DUEÑO/REPO --repo DUEÑO/REPO --notify USUARIO [--max-hours 7] [--dry-run]
#
# Solo usa la biblioteca estándar y `gh`, con el token de GH_TOKEN. Un error de la
# API termina con 1: la corrida falla, y GitHub también avisa eso por correo.

require 'json'
require 'open3'
require 'optparse'
require 'time'

module BinanceFlow
  class SilenceWatch
    SILENT = 'La captura dejó de publicar'
    BACK = 'La captura volvió a publicar'
    RETURNED = 'volvió a publicar'
    # El token de Actions. Cualquiera puede abrir un issue con el mismo título.
    AUTHOR = 'github-actions[bot]'
    HOUR = 3600
    REMIND_AFTER = 24 * HOUR
    # Más adelante que esto, el reloj de una de las dos máquinas está mal.
    CLOCK_MARGIN = HOUR
    PAGE = 100

    class Error < StandardError; end

    def self.main(arguments)
      options = { max_hours: 7.0 }
      rest = OptionParser.new do |on|
        %i[source repo notify].each { |name| on.on("--#{name} NAME") { options[name] = _1 } }
        on.on('--max-hours HOURS', Float) { options[:max_hours] = _1 }
        on.on('--dry-run') { options[:dry_run] = true }
      end.parse(arguments)
      missing = %i[source repo notify].reject { options[_1] }
      raise Error, "missing --#{missing.join(' --')}" if missing.any?
      raise Error, "unexpected #{rest.join(' ')}" if rest.any?

      new(**options).run
      0
    rescue Error, OptionParser::ParseError => e
      warn "silence_watch: #{e.message}"
      1
    end

    def initialize(source:, repo:, notify:, max_hours:, dry_run: false, now: Time.now)
      @source = source
      @repo = repo
      @notify = notify
      @max_seconds = max_hours * HOUR
      @dry_run = dry_run
      @now = now
    end

    def run
      last = last_line
      silence = @now - last
      raise Error, "the last line is from the future: #{last.iso8601}" if silence < -CLOCK_MARGIN

      silent = silence > @max_seconds
      puts "last line #{last.iso8601}, #{duration(silence)} ago: #{silent ? 'silent' : 'fine'}"
      silent ? alert(last, silence) : recover(last)
    end

    private

    # El instante que kant le puso al commit de la línea más nueva.
    def last_line
      commit = api("repos/#{@source}/commits", per_page: 1).first or raise Error, "#{@source} has no commits"
      Time.iso8601(commit.dig('commit', 'committer', 'date')).utc
    end

    # El aviso del silencio en curso, abierto o cerrado a mano. El de uno que ya
    # terminó lleva el otro título.
    def notice
      api("repos/#{@repo}/issues", creator: AUTHOR, state: 'all', per_page: PAGE)
        .find { _1['title'] == SILENT && !_1.key?('pull_request') }
    end

    def alert(last, silence)
      found = notice
      if found.nil?
        act("open the notice") { api("repos/#{@repo}/issues", 'POST', title: SILENT, body: text(last, silence)) }
      elsif found['state'] == 'open' && !told_lately?(found)
        act("remind on ##{found['number']}") { comment(found, "@#{@notify}: sigue sin publicar. #{since(last, silence)}") }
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

    def recover(last)
      found = notice or return
      act("close ##{found['number']}") do
        # Si el cierre falló en la corrida anterior, ya lo dijo.
        unless last_told(found)&.fetch('body')&.include?(RETURNED)
          comment(found, "@#{@notify}: #{RETURNED}. La línea más nueva es del #{stamp(last)}.")
        end
        api("repos/#{@repo}/issues/#{found['number']}", 'PATCH', title: BACK, state: 'closed')
      end
    end

    def text(last, silence)
      <<~TEXT
        @#{@notify}: la captura dejó de publicar. #{since(last, silence)} Lo normal es una cada tres horas.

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

    def comment(issue, body) = api("repos/#{@repo}/issues/#{issue['number']}/comments", 'POST', body: body)

    def act(what)
      puts @dry_run ? "would #{what}" : what
      yield unless @dry_run
    end

    # Con GET, gh pone los campos en la query.
    def api(path, method = 'GET', **fields)
      command = ['gh', 'api', '-X', method, path, *fields.flat_map { |name, value| ['-f', "#{name}=#{value}"] }]
      output, error, status = Open3.capture3(*command)
      raise Error, "#{method} #{path} failed: #{error.strip[0, 300]}" unless status.success?

      JSON.parse(output)
    rescue JSON::ParserError, SystemCallError => e
      raise Error, "#{method} #{path} failed: #{e.message[0, 300]}"
    end
  end
end

exit BinanceFlow::SilenceWatch.main(ARGV) if $PROGRAM_NAME == __FILE__
